# Components & Reactivity (`.lynx`)

## Static vs. Interactive Islands

- **Static components** (no `state()`, `context()`, `live()`, `call()`, or `on*` handlers) render pure HTML on the server and ship **0 bytes of JavaScript** to the browser.
- **Interactive islands** compile their reactive expressions and event handlers to minimal JS targeting `window.__lyn`, hydrating in place with zero virtual-DOM takeover of surrounding static markup.

## Component Syntax

PascalCase `def Name(props...)` defines a JSX component; lowercase `def fn_name(args...)` defines a server function. The browser can call it over RPC when the code of some component does, in an event handler, in markup that follows state, or through `live()` or `call()`; any other function is out of reach from outside:

```elixir
def Counter(label \\ "Clicks", step \\ 1) do
  count = state(0)
  doubled = count * 2

  <div>
    <span>{label}: {count} (×2 = {doubled})</span>
    <button onClick={fn -> count = count + step end}>+{step}</button>
  </div>
end
```

## Reactivity Primitives

- `x = state(initial)` — reactive island state.
- `theme = context("theme", "light")` — shared reactive context synced across islands (guarded by `Lyn.Context.define/3` policies & strict mode).
- `rows = live("channel", query_fn())` or `rows = live(query_fn())` — live-updating server queries (table reads auto-tracked!).
- `{data, status, error, loading, run, progress} = call("/api/...", method: :post, lazy: true)` — declarative async client calls & uploads with progress.
- `z = z_index(:modal)` / `z_index_next(:modal)` — synchronized server + browser z-index stacking layers.
- `permission="tasks.create"` / `is_allowed("tasks.create")` — server + browser Granular RBAC UI gating.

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
- a name that gets a new value (`label = label <> "!"`): what reads it sees the value it had there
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

### What Can't Be Followed

What the browser couldn't keep up to date is a compile error at its line, from `lynx check`, `compile` and `serve`, and in
the editor:

```text
ui/pages/cart.lynx:4:5: n is state, so n = ... in the component's body would show in the first page only. Give the
computed value a name of its own, and change state in an event handler
```

- Assigning state in the body, and `state()`, `context()`, `live()` or `call()` anywhere but as a statement of their own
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

## Security Guarantees

- **H-24 (`sendOnly`)**: The compiler statically computes which captured server props/subkeys browser JS actually reads, and under which conditions, and strips everything else before serializing `<script data-pe-state>` (see [Branches for Some Visitors Only](#branches-for-some-visitors-only)).
- **H-25**: Compile-time rejection of lowercase `onclick={}`, `srcdoc={}`, `{...spread}`, duplicate attributes, and `html={}` with children; runtime URL/srcset sanitization blocks `javascript:`, `vbscript:`, `data:text/html`, and `data:image/svg+xml`.
- **H-26**: Browser stdlib (`runtime/dist/elixir.json`) guards dynamic property access (`ex_get`, `map_put`) against `__proto__`, `constructor`, and `prototype`.
- **H-27**: Embedded `<script data-pe-state>` JSON escapes `<`, `>`, `&`, `'`, U+2028, U+2029, and invalid UTF-8 sequences.
