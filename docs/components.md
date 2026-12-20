# Components and State

A component is a function whose name starts with a capital letter. It returns markup:

```elixir
# ui/components/price_tag.lynx
def PriceTag(amount, currency \\ "EUR") do
  <span class="price">{currency} {number_format(amount, 2)}</span>
end
```

```html
<PriceTag amount={12.5} />   <!-- <span class="price">EUR 12.50</span> -->
```

A lowercase function in the same file is not a component: it is a [server function](#server-functions).

## Static and interactive

A component without state and without event handlers is **static**. The server renders it and the browser gets its HTML, and
nothing else.

A component becomes **interactive** (an island) when it uses `state()`, `context()`, `live()`, `call()` or an event handler
such as `onClick`. The server still renders its HTML. The browser also gets a small script with that component's handlers
and the expressions that can change, and only the runtime functions they use.

Split a page so that the parts that react are small. A static page with one interactive button ships the code of the button.

`lynx list` shows which is which.

## Props

Attributes become arguments, matched by name. Give optional ones a default with `\\`; a missing prop without a default is
`nil`.

```elixir
def Badge(label, tone \\ "gray", big \\ false) do
  <span class={["badge", "badge-" <> tone, if(big, do: "badge-big")]}>{label}</span>
end

def Example() do
  <p>
    <Badge label="New" />
    <Badge label={"#{3} left"} tone="red" big />
  </p>
end
```

- `name="text"` passes a string, `name={expression}` the value of an Elixir expression, and `name` alone passes `true`.
- What is between the tags arrives as the prop `children`.
- There is no spread (`{...props}`): write each attribute out.
- Types on a component's arguments (`amount :: integer`) are read for [pages](pages.md#parameters-from-the-address) only.

```elixir
def Panel(title, children) do
  <section class="panel">
    <h2>{title}</h2>
    {children}
  </section>
end
```

### Where a component is found

A component can use any other component of the project by its name, without an import. Lyn looks in the same file first,
then in the whole project. When two files have a component with the same name, write the full name:
`<App.Ui.Shop.Card />`. `lynx list` prints the full names.

The full name is the namespace from `lyn.json`, the folders below it, and the component: `ui/shop/cards.lynx` with
`def Card(...)` is `App.Ui.Shop.Card`. The file's name isn't part of it, so two files in one folder can't both have a
`Card`: that is a compile error.

`defcomponent Card(title) do` and `def Card(title) do` mean the same.

## Markup

Markup is a value. It can stand wherever an expression can: returned, in a variable, in an `if`, in a `fn`.

```elixir
def Menu(items) do
  empty = <p>Nothing here yet.</p>

  <nav>
    {if items == [], do: empty}
    <ul>
      {for item <- items do
        <li><a href={item["url"]}>{item["title"]}</a></li>
      end}
    </ul>
    {/* a comment, not sent to the browser */}
  </nav>
end
```

`{...}` holds one Elixir expression:

| Value | Shows |
| --- | --- |
| a string or number | its text, escaped |
| `nil`, `true`, `false` | nothing |
| markup | the markup |
| a list | its items, one after another |

Text in markup is escaped, always. A line break between two pieces of text becomes a space. The entities `&amp;`, `&lt;`,
`&gt;`, `&quot;`, `&apos;`, `&nbsp;`, `&times;`, `&minus;`, `&rarr;`, `&larr;`, `&hellip;`, `&mdash;`, `&ndash;` and `&copy;`
are known; any other is shown as written, so type the character itself (`€`).

`<>...</>` groups elements without adding one.

### Attributes

HTML attributes are written as in HTML. A few take Elixir values:

| Attribute | Value |
| --- | --- |
| `class` | A string, a list (`nil`, `false` and `""` are left out), or a map of class to condition: `%{"on" => open}`. `className` works too |
| `style` | A string, or a map: `%{"color" => "red", "top" => "4px"}` |
| `disabled`, `checked`, `selected`, `hidden`, `readonly`, `required`, `multiple`, `open`, `autofocus`, `novalidate` | Present when the value is true |
| `aria-*`, `draggable`, `spellcheck`, `contenteditable` | `true` and `false` are written out as text |
| `value` on `<textarea>` and `<select>` | Sets the text, or selects the option |
| `html` | Raw HTML for the inside of the element, see below |
| `key` | Names a row of a list, see [Lists](#lists) |
| anything else | `nil` and `false` leave it out, `true` writes the bare name |

Links are checked: `href`, `src`, `action` and the like accept `http`, `https`, `mailto`, `tel`, `sms` and `blob` addresses and
relative ones. Anything else, such as `javascript:`, becomes `about:blank`.

### HTML you already have

`html` puts a string into an element without escaping it. Only give it HTML that you made or cleaned yourself:

```elixir
def Article(body_html) do
  <article html={body_html}></article>
end
```

In a static component, `{raw_html("<b>bold</b>")}` does the same without an element around it.

### Style and script elements

`{` starts an expression in `<style>` and `<script>` too, so write CSS as a string, or keep it in `public/`:

```elixir
def Styles() do
  <style>{".card { color: #334 }"}</style>
end
```

## State

`state(value)` makes a variable of the component that the browser keeps. Assign it in an event handler, and whatever reads
it changes on the page:

```elixir
# ui/pages/index.lynx
def Index() do
  count = state(0)
  name = state("")
  double = count * 2

  <main>
    <p>{count} doubled is {double}</p>
    <button disabled={count >= 10} onClick={fn -> count = count + 1 end}>Add one</button>
    <input value={name} onInput={fn e -> name = e.target.value end} />
    <p>Hello, {if name == "", do: "stranger", else: name}</p>
  </main>
end
```

- `x = state(...)` goes at the top level of the component, one per line.
- The first value comes from the server: `state(list_tasks())` runs the query while the page renders.
- A variable computed from state, like `double`, follows it. It is computed in the browser, so it can use what is in
  [Elixir in the Browser](browser-stdlib.md).
- Give a state variable a new value in event handlers or in the body, not in both (see [Conditions](#conditions-if)).
- Only the server runs the component's body. The browser runs the handlers and the expressions that read state.

State holds what JSON can hold: strings, numbers, booleans, `nil`, lists, and maps. Maps arrive in the browser with string
keys, so use string keys from the start: `task["title"]`. Atoms become strings. Tuples, dates and other structs are refused:

```text
state 'due' contains non-JSON-serializable value: ~D[2026-12-18]
```

Convert them first (`Date.to_iso8601(due)`). A row of a [model](database.md#models) is allowed, and goes without its `hidden` columns.

### Lists and maps

Elixir's data doesn't change in place. Assign a new value:

```elixir
def Shopping() do
  items = state([%{"id" => 1, "name" => "Tea", "done" => false}])
  draft = state("")

  add = fn ->
    items = items ++ [%{"id" => Enum.count(items) + 1, "name" => draft, "done" => false}]
    draft = ""
  end

  toggle = fn id ->
    items = Enum.map(items, fn item -> if item["id"] == id, do: %{item | "done" => !item["done"]}, else: item end)
  end

  <section>
    <input value={draft} onInput={fn e -> draft = e.target.value end} />
    <button onClick={add}>Add</button>
    <ul>
      {Enum.map(items, fn item ->
        <li key={item["id"]} class={%{"done" => item["done"]}} onClick={fn -> toggle.(item["id"]) end}>{item["name"]}</li>
      end)}
    </ul>
  </section>
end
```

## Conditions: `if`

An `if` that reads state works the way it reads. The value it gives updates in the browser, and so does the markup a
component returns from one:

```elixir
def load_messages(user) do
  db("messages") |> Query.where("user_id", user["id"]) |> Query.get()
end

def Inbox(user) do
  messages = state(load_messages(user))
  opened = state(nil)

  label =
    cond do
      length(messages) > 9 -> "Lots of messages"
      messages != [] -> "#{length(messages)} messages"
      true -> "No messages"
    end

  if opened do
    <article>
      <button onClick={fn -> opened = nil end}>Back</button>
      <p>{opened["body"]}</p>
    </article>
  else
    <section>
      <h2>{label}</h2>
      <ul>{for m <- messages, do: <li key={m["id"]} onClick={fn -> opened = m end}>{m["subject"]}</li>}</ul>
    </section>
  end
end
```

The browser turns the branches into conditional expressions: `label` is recomputed from them, and when `opened` changes
it renders the markup that now applies. These work too, in the body and inside `{...}`:

- `unless`, `cond`, `with`, `case`, and any of them nested; `&&`, `||`, `and`, `or`, `not`
- patterns in `case`, `fn` and `=`: values, `^pin`, names, `_`, tuples, lists (`[first | rest]`), maps, `"id:" <> rest`,
  and `when`
- a name that gets a new value (`label = label <> "!"`): what reads it sees the value it had there. The name may be declared
  with `state()`, see below
- markup in a local (`panel = <div>...</div>`), functions written in the component, and `for` without options
- a handler that reads such a local sees its current value, and the branches can choose the handler itself
  (`onClick={if editing, do: save, else: edit}`)

`Page.title/1`, `Page.meta/2`, `Page.head/1` and `Page.redirect/1` follow the same conditions as statements of the body:
after `if n > 0, do: Page.title("New")`, the title is the one from before while `n` is 0.

A branch doesn't change names outside it. That is Elixir's own rule, so `label = if n > 0, do: "a", else: "b"` works, and
`if n > 0 do label = "a" end` is a compile error instead of a label that stays.

When state chooses between the component's returns, its element is a `<div style="display:contents">` around the markup
that applies. HTML allows no `<div>` directly inside `<tbody>` or `<tr>`, so keep the `<tr>` outside such a component.

### Branches for Some Visitors Only

The server decides a condition that reads no state. The browser gets the answer, and the page carries nothing that only
the other branch reads:

```elixir
def Salaries(is_admin, rows) do
  shown = state(false)

  cond do
    not is_admin -> <p>Ask your manager for access.</p>
    shown -> <ul>{for r <- rows, do: <li key={r["name"]}>{r["name"]}: {r["salary"]}</li>}</ul>
    true -> <button onClick={fn -> shown = true end}>Show salaries</button>
  end
end
```

A visitor who isn't an admin gets no `rows`. The same goes for a value in a branch (`label = if is_admin, do: secret`),
for `Page.title(secret)` in one, for what is inside `permission="..."`, and for the part of a condition that reads no
state: `shown and is_admin`, in any order, behind `not`, as `{shown, is_admin}` in a `case`, or in a local set in steps
(`show = shown`, `show = show && is_admin`, then `if show do` or `if show == true do`). Such a condition can use anything
Elixir can, as it never runs in the browser. A function in a branch the server ruled out isn't called.

A condition on state that is asked twice has one answer, so a guard may come first: after
`shown and not is_admin -> ...` in a `cond`, what is behind the next `shown -> ...` isn't sent to a visitor who isn't an
admin. Comparisons of one value with numbers, strings, `true`, `false` or `nil` are known to exclude each other: `n == 0`
and `n > 5`, or `n > 0` and `n <= 0`. The compiler doesn't link others (`n > 0` with a function that tests it, or with
`rem(n, 2) == 0`), and it doesn't know that `n` is a whole number or `shown` only `true` or `false`: what either can lead
to is sent. The safest guard reads no state: `if not is_admin do`.

Of a map that the browser gets, only the fields its code reads by name are sent: `user["name"]` or `user.name` sends the
name, not the rest of `user`. Of the rows of a list, the fields read in `for r <- rows`, or in the function given to
`Enum.map`, `filter`, `find`, `sort_by` and the like.

What it doesn't cover:

- The code of every branch, with the text written in it, is in the page's JavaScript. A secret doesn't belong in it as a
  literal: pass it as data.
- It is about what the page holds. A server function that some component calls in the browser can be called by anyone,
  whether or not the server showed them that component: check permissions in it (see [Auth & Middleware](auth-and-middleware.md)).
- What `state()`, `context()` and `live()` start with is always sent, whichever branch reads it. So give them data the
  visitor may have: `rows = state(if is_admin, do: load_rows(), else: [])`.
- What an event handler reads is sent to every page that can come to show its element: conditions on state inside the
  handler don't narrow it, as state may have changed by then. Conditions without state do, unless they call a function
  of the app, which then runs when the event comes.
- A value read as a whole is sent whole: `json_encode(user)`, `row[column]` with a name from data, a row given to a
  function, and what an event handler reads from a list. Pass what is shown: `names = Enum.map(rows, & &1["name"])`.
- A condition inside the arguments of a function (`Enum.any?([shown && is_admin])`) isn't taken apart.

The server decides when it renders the page, also for a branch the page doesn't show yet. It can run the code of a
condition again for that, so a condition shouldn't change anything. Where it fails (`user["role"]` is fine for a `nil`
user, `user.role` isn't), it counts as `nil`.

When the body chooses a value, you can declare it with `state()` to show readers that it changes on the page:

```elixir
def Meter() do
  count = state(0)
  level = state("low")
  level = if count > 2, do: "high", else: level

  <button onClick={fn -> count = count + 1 end}>{count} is {level}</button>
end
```

`level` starts at `"low"` and follows `count`. Because the body gives it a new value, it is a computed value and works exactly
like `level = "low"`. If nothing it reads is state, it is computed once, on the server. Event handlers can't change it.

### What Can't Be Followed

What the browser couldn't keep up to date is a compile error at its line, from `lynx check`, `compile` and `serve`, and in
the editor:

```text
ui/pages/cart.lynx:4:5: state variable "n" is computed in the component body and also changed in an event handler. Change it
in one place: compute it in the body, or let handlers change it and compute a second variable from it
```

- Assigning the same `state()` variable in the body and in an event handler: what the handler set would be lost at the next
  change. Let handlers change one variable, and compute a second one from it.
- Assigning a `context()`, `live()` or `call()` variable in the body: its value comes from elsewhere. Give the computed value
  a name of its own.
- `state()`, `context()`, `live()` or `call()` anywhere but as a statement of their own
  at the top of the component.
- Functions the browser doesn't have, given something that depends on state: a `defp`, `Date.diff/2`,
  `String.jaro_distance/2`. Use a `def`, which the browser calls on the server, or compute the value from props, where
  all of Elixir works.
- `try`, `for` with `into:` or `reduce:`, and patterns on structs or binaries, on a value that depends on state.
- `{children}`, a component with state, or one from another file, in markup that state chooses, and props that depend on
  state for such a component. Keep it in markup that stays and hide what is around it: `<div hidden={not open}>{children}</div>`.
  Components without state from the same file work.
- A parent's handler (`onClick={on_close}`) on an element in such markup.
- In an event handler, a call to the server inside `Enum.filter` and the like (`each`, `map` and `flat_map` wait for each
  answer), and a `rescue` that tells apart other errors than `RpcError`.
- `Page.status/1` and `Page.not_found/0` that depend on state, and `Page.title/1` in a loop that does.

A component with state renders the markup inside it on its own, so `<Box><p>{n}</p></Box>` raises when the page renders if
`Box` has state and `n` is the state of the component around it.

## Lists

Use `Enum.map` for a list that can change. Give each row a `key` that stays with its data, usually the id, so that the browser
moves and removes the right elements, and an input in a row keeps its focus and its text.

`for` does the same: `{for item <- items, do: <li key={item["id"]}>{item["name"]}</li>}`.

## Event handlers

Every DOM event has an attribute in camel case: `onClick`, `onInput`, `onChange`, `onSubmit`, `onKeyDown`, `onFocus`, `onBlur`,
`onScroll`, `onDrop`. `onDoubleClick` is `dblclick`. A handler is a `fn`, with the browser's event as an optional argument:

```elixir
def Search(on_search_url \\ "/search") do
  query = state("")

  submit = fn e ->
    e.preventDefault()
    navigate(on_search_url <> "?q=" <> URI.encode_www_form(query))
  end

  <form onSubmit={submit}>
    <input value={query} onInput={fn e -> query = e.target.value end}
           onKeyDown={fn e -> if e.key == "Escape", do: query = "" end} />
    <button>Search</button>
  </form>
end
```

- `submit = fn ... end` in the component's body names a handler. Other handlers can call it: `submit.(e)`. Markup can call one that
  gives a value: `{price.(item)}`.
- Several statements go on their own lines, or after a `;`.
- `(e) => query = e.target.value` is accepted as a short form of `fn e -> ... end`.
- The browser's own objects are there: `window`, `document`, `console`, `localStorage`, `setTimeout`, `Math`, `JSON`, `Date`,
  `FormData`, `File` and more. `Date.new()` makes a `new Date()`. `alert("Saved")` works.

Handlers are compiled to JavaScript. [Elixir in the Browser](browser-stdlib.md) lists what they can use.

A handler attribute in lowercase is an error when you compile:

```text
Lowercase event attribute 'onclick={...}' is forbidden on <button>; use camelCase 'onClick={...}'
```

### Handlers as props

A component can take a handler as a prop and put it on its own element. The prop's name has to look like an event's, `on` and
a capital letter:

```elixir
def ConfirmButton(label, onConfirm) do
  <button class="confirm" onClick={onConfirm}>{label}</button>
end

def Danger() do
  deleted = state(false)

  <div>
    <ConfirmButton label="Delete" onConfirm={fn -> deleted = true end} />
    <p>{if deleted, do: "Gone", else: "Still here"}</p>
  </div>
end
```

With any other name (`on_confirm`), the button does nothing.

### When an element appears

`onMount` runs once when its element is on the page, with the element as its argument. Use it to start a chart or focus an input:

```elixir
def FocusedInput() do
  <input onMount={fn el -> el.focus() end} />
end
```

### Drag and drop

The drag events work as in the browser:

```elixir
def Board() do
  todo = state(["Write", "Test"])
  done = state([])

  <div>
    <ul>
      {Enum.map(todo, fn t ->
        <li key={t} draggable={true} onDragStart={fn e -> e.dataTransfer.setData("text/plain", t) end}>{t}</li>
      end)}
    </ul>
    <ul class="done" onDragOver={fn e -> e.preventDefault() end}
        onDrop={fn e ->
          e.preventDefault()
          task = e.dataTransfer.getData("text/plain")
          todo = Enum.reject(todo, fn t -> t == task end)
          done = done ++ [task]
        end}>
      {Enum.map(done, fn t -> <li key={t}>{t}</li> end)}
    </ul>
  </div>
end
```

## Server functions

A lowercase `def` in a `.lynx` file can be called from a handler. The call is an HTTP request to the server; the handler goes on
with the answer:

```elixir
# ui/pages/stock.lynx
def reserve(sku :: string, amount :: integer \\ 1) do
  if amount > 5, do: raise(RpcError.new("Only 5 left", 409, %{"left" => 5}))
  %{"sku" => sku, "reserved" => amount}
end

def Stock() do
  wanted = state(1)
  message = state("")

  <main>
    <button onClick={fn -> wanted = wanted + 1 end}>{wanted}</button>
    <button id="reserve" onClick={fn ->
      try do
        result = reserve("MUG-1", wanted)
        message = "Reserved #{result["reserved"]}"
      rescue
        e -> message = "#{e.message} (#{e.status})"
      end
    end}>Reserve</button>
    <p>{message}</p>
  </main>
end
```

There is no `await`: handlers wait by themselves.

> **A `def` that browser code calls is public.** Anybody can call it at `/_lyn/rpc` with any arguments, also who was never shown the
> button. Put `@auth` or `@permission` above it, and check that what it changes belongs to the visitor. A `def` that no handler, no
> markup that follows state, no `live()` and no `call()` uses doesn't answer there: it is for your server code, its own address
> (`@route`) or the admin console. `lynx check` and the server find the callers each time they compile.

**Arguments** are checked against the types you write:

| Type | Accepts |
| --- | --- |
| `string`, `binary` | a string |
| `integer`, `int` | a whole number |
| `float`, `number` | a number, as a float |
| `boolean`, `bool` | `true` or `false` |
| `list`, `array` | a list or a map |
| `map`, `object` | a map |
| none, or `any` | anything |

`string | nil` accepts `nil` as well. A wrong argument answers with status 400: `Argument 'amount' must be an integer`. Without a
type, the function gets whatever the caller sent, so write the types.

**Results** go back as JSON. Maps get string keys, and a model row goes without its hidden columns.

**Errors.** `raise RpcError.new(message, status, data)` reaches the handler's `rescue e ->` with `e.message`, `e.status` and `e.data`.
A failed `validate!` arrives with status 422 and the messages in `e.data["errors"]`. Any other exception becomes
`Server function App.Ui.Pages.reserve() failed` with status 500, and the real message stays on the server. (The development server
sends the real message.) When nothing rescues the error, it goes to the console.

`rescue e in RpcError ->` takes only what the server function raised for the visitor; a clause `e ->` after it takes the rest.

Two calls that run at the same time may finish in any order, and the last answer wins. Use [`call()`](#calling-urls-and-watching-progress) where only
the newest one counts.

### Functions in another file

Each file becomes a module named after it, with `Lynx` at the end: `ui/actions/todos.lynx` is `App.Ui.Actions.TodosLynx`. Alias it, and
call its functions in handlers and on the server alike:

```elixir
# ui/components/todo_list.lynx
alias App.Ui.Actions.TodosLynx, as: Todos

def TodoList() do
  text = state("")
  saved = state("")

  <form onSubmit={fn e -> e.preventDefault(); saved = Todos.add(text)["title"] end}>
    <input value={text} onInput={fn e -> text = e.target.value end} />
    <p>{saved}</p>
  </form>
end
```

Server functions are known by folder and name, like components. Two files in one folder can't both have a `def load()`: the calls
of both pages reach the one loaded last. Give them different names, or put the pages in different folders.

### In markup

A server function in markup that reads state is called again when the state changes. The old text stays until the answer is here:

```elixir
def shipping(total :: float) do
  if total > 50, do: "free", else: "EUR 4.95"
end

def Cart() do
  total = state(10)

  <div>
    <button onClick={fn -> total = total + 15 end}>Add a mug</button>
    <p>Total {total}, shipping {shipping(total)}</p>
  </div>
end
```

## Calling URLs and watching progress

`call()` wraps a request in state: what came back, whether it is running, and what went wrong.

```elixir
def Rates() do
  {rates, status, error, loading, reload} = call("/api/rates", initial: %{"usd" => "-"})

  <section>
    <p>{status}: {rates["usd"]}</p>
    <button disabled={loading} onClick={reload}>{if loading, do: "Loading...", else: "Reload"}</button>
    {if error, do: <p class="error">{error}</p>}
  </section>
end
```

The tuple has up to six names. Use `_` for those you don't need, and leave out the last ones:

| Position | Holds |
| --- | --- |
| 1 | The answer: JSON, or text. `initial` before the first one |
| 2 | `"idle"`, `"loading"`, `"success"` or `"error"` |
| 3 | The error's message, or `nil` |
| 4 | `true` while a request runs |
| 5 | A function that starts the request |
| 6 | The upload's progress, 0 to 100 |

| Option | Default | Meaning |
| --- | --- | --- |
| `method` | `"GET"` | The HTTP method |
| `body` | none | A map is sent as JSON, a `File` as an upload named `file`. May read state |
| `headers` | none | A map of headers |
| `initial` | `nil` | The first value of position 1 |
| `lazy` | `false` | `true`: don't start by itself when the page opens |

Starting a request again cancels the one before, and its answer is ignored.

Start it with arguments to send something else: `run.(body)`, or `run.(url, body)`. The arguments of a handler go along when you write
`onClick={run}` without a `fn`, which is fine for buttons.

To wrap a server function, pass a `fn`. Its result isn't kept in position 1; assign it to state yourself:

```elixir
def sum(a :: integer, b :: integer) do
  a + b
end

def Adder() do
  total = state(0)
  {_, status, _, loading, add} = call(fn a, b -> total = sum(a, b) end, lazy: true)

  <button disabled={loading} onClick={fn -> add.(2, 3) end}>{total} ({status})</button>
end
```

See [Uploads and Storage](uploads-and-storage.md) for a progress bar.

## Permissions in markup

Put `permission="tasks.delete"` on an element or a component, and visitors without that permission don't get it. In code, ask
`is_allowed("tasks.delete")`. See [Admin and Permissions](admin.md#permission-objects).

## What the page holds

The state of an island is in the page's source as JSON. So are the props and variables that its browser code reads, and no others:
a prop that only the server uses stays there.

Of a map, only the fields that the code reads by name are sent, and of the rows of a list the fields that the `fn` of an `Enum` function or
a `for` reads. A value that is used as a whole (`json_encode(user)`, `row[column]`, a list in a handler) is sent whole. What only some
visitors may see stays out of the page of the others: see [Branches for Some Visitors Only](#branches-for-some-visitors-only).

```elixir
def Member(name, since) do
  open = state(false)

  <div>
    <button onClick={fn -> open = !open end}>{name}</button>
    {if open, do: <p>Member since {since}</p>}
  </div>
end
```

This page has `"props": {"since": "2024"}` in it. `name` is in markup that never changes, so the browser doesn't need it.

The code of handlers, with the text in them, can be read by anyone. Secrets belong on the server.

## When something fails

An error in a handler or in a part of the page is reported in the console, with the component's name. The rest of the page goes on.
`window` also gets a `lyn:error` event, to send errors to your own log:

```html
<script>
  addEventListener('lyn:error', (event) => {
    const { error, component, where } = event.detail
    navigator.sendBeacon('/api/browser-errors', JSON.stringify({ message: String(error), component, where }))
  })
</script>
```

## Common mistakes

| What you see | Why |
| --- | --- |
| `<Row> is in markup the browser renders again` | Components with state, and those of other files, can't be in markup that state chooses: see [What Can't Be Followed](#what-cant-be-followed) |
| `Unknown Lyn component <Card>` | There is no such component, or there are two: use the full name |
| `Duplicate attribute 'class' on <div>`, `Mismatched closing tag: expected </main>, got </div>` | The markup, at the line and column given |
