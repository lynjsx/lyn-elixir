# Shared State: `context()`

`state()` belongs to one component. `context()` is a value that every component on the page shares: a cart, a theme, whether a menu is
open. Change it in one, and all the others follow.

```elixir
# ui/components/cart.lynx
def CartCount() do
  cart = context("cart", [])

  <b class="cart-count">{Enum.count(cart)} in your cart</b>
end

def AddToCart(sku) do
  cart = context("cart", [])

  <button class="add" onClick={fn -> cart = cart ++ [sku] end}>Add {sku}</button>
end
```

The first argument names the value; it must be a plain string. The second is its first value, for when nobody has set it.

The value lives as long as the page is open, and stays when the visitor moves to another page of the app. Loading the page anew starts
over, so keep what must last on the server.

| | `state()` | `context()` |
| --- | --- | --- |
| Belongs to | one component on the page | all components that name it |
| Stays while the visitor moves between pages | only in a layout that stays | yes |
| Can hold | what JSON can hold | the same |

## Set it on the server

`Context.define` names a value and the function that works it out. It runs for each request in which a component asks for the value:

```elixir
# app/boot.exs
Lyn.Context.define("theme", fn -> Lyn.Auth.Session.get("theme", "light") end)
Lyn.Context.define("user_name", fn -> (Lyn.Auth.user() || %{})["name"] end)
```

```elixir
# ui/components/theme.lynx
def save_theme(theme :: string) do
  clean = validate!(%{"theme" => theme}, %{"theme" => "required|in:light,dark"})
  Lyn.Auth.Session.put("theme", clean["theme"])
  clean["theme"]
end

def ThemeButton() do
  theme = context("theme", "light")

  <button class="theme" onClick={fn -> theme = save_theme(if theme == "light", do: "dark", else: "light") end}>
    {theme}
  </button>
end
```

For one request, use `Context.set("key", value)`, for example in a layout, before the components that read it. Ordinary server code reads
values with `Context.get("key", default)`. A component that reads a value with `Context.get` stays static.

## Who may read it

`Context.define` takes these options:

| Option | Meaning |
| --- | --- |
| `guard: fn -> ... end` | Must return `true`, or reading the value raises an error. A `fn` with one argument gets the component's name |
| `allow: ["App.Ui.Cart.*"]` | Only components whose full name fits a pattern may read it |
| `server_only: true` | `context()` refuses it, so it can't get into the page. `Context.get` works |

```elixir
Lyn.Context.define("api_token", fn -> Lyn.Config.Env.get("API_TOKEN") end, server_only: true)
Lyn.Context.define("margins", fn -> [10, 12] end, guard: fn -> Lyn.Auth.can?("finance") end)
```

```text
Context 'api_token' is server-only and cannot be bound to the browser in <App.Ui.Cart.CartCount>
Access to context 'margins' is forbidden
```

These rules are about who gets a value. Once it is in the page, the visitor can read and change it there. Never take a context value that
comes back from the browser as proof of anything.

## Find typing mistakes

A misspelled name makes a second, separate value. Turn on strict mode in the bootstrap file, and a name that nothing defined is an error:

```elixir
Lyn.Context.strict(true)
```

```text
Unknown context key 'them' (did you mean 'theme'?)
```

In strict mode every name has to come from `Context.define` or `Context.set`.

## Layers: `z_index`

Dialogs, menus and messages need to lie on top of each other in the right order. Instead of picking numbers, name the layer:

```elixir
def Dialog(title) do
  open = state(false)
  layer = state(0)

  <div>
    <button onClick={fn -> open = true; layer = z_index_next("modal") end}>{title}</button>
    {if open, do:
      <div class="dialog" style={"position:fixed;inset:20%;z-index:#{layer}"}>
        <button onClick={fn -> open = false; z_index_release("modal", layer) end}>Close</button>
      </div>
    }
  </div>
end
```

| Layer | `base` | `sticky` | `dropdown` | `overlay` | `drawer` | `modal` | `popover` | `toast` | `tooltip` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Value | 0 | 100 | 200 | 300 | 400 | 500 | 600 | 700 | 800 |

| Function | Gives |
| --- | --- |
| `z_index("modal", 5)` | The layer's value, plus an offset: 505 |
| `z_index_next("modal")` | The next free number in the layer: 501, then 502. The newest dialog is on top |
| `z_index_current("modal")` | The highest number in use |
| `z_index_release("modal", number)` | Gives a number back when its dialog closes |

`Lyn.Ui.ZIndex.css_vars()` returns the layers as CSS variables (`--z-modal:500;`) for your stylesheet. `Lyn.Ui.ZIndex.configure/1` changes the numbers on
the server only: the browser keeps the ones above.
