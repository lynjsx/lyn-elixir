# Pages, Layouts and Navigation

Every file in `ui/pages/` whose component has the same name as the file is a page. Its path is its address.

```elixir
# ui/pages/about_us.lynx
def AboutUs() do
  Page.title("About us")

  <main>
    <h1>About us</h1>
    <p>A small tea house.</p>
  </main>
end
```

This one is at `/about-us`.

## Addresses

| File | Component | Address |
| --- | --- | --- |
| `ui/pages/index.lynx` | `def Index()` | `/` |
| `ui/pages/about_us.lynx` | `def AboutUs()` | `/about-us` |
| `ui/pages/blog/index.lynx` | `def Index()` | `/blog` |
| `ui/pages/blog/post.lynx` | `def Post(slug)` | `/blog/post/{slug}` |
| `ui/pages/users/index.lynx` | `def Index(id :: integer)` | `/users/{id}` |

Arguments without a default become parts of the address, in order, after the file's path. A component whose name doesn't match its
file is an ordinary component, so a page's file can hold helpers of its own.

To choose the address yourself, put `@route` above the component. It works in any file, not only in `ui/pages/`:

```elixir
# ui/shop/product_page.lynx
@route "/products/{slug}"
def ProductPage(slug :: string, tab \\ "details") do
  product = find_product(slug)
  if is_nil(product), do: Page.not_found()

  Page.title(product["name"])

  <main>
    <h1>{product["name"]}</h1>
    <p>{if tab == "details", do: product["text"], else: "No reviews yet"}</p>
  </main>
end

defp find_product(slug) do
  Enum.find([%{"slug" => "mug", "name" => "Mug", "text" => "Holds tea."}], fn p -> p["slug"] == slug end)
end
```

`{slug}` matches one part of an address. When two routes match, one with fixed text wins over one with a parameter, so `/products/new`
and `/products/{slug}` can exist together. `:slug` means the same as `{slug}`.

For every request, Lyn looks for an [endpoint](endpoints.md) first, then for a file in `public/`, then for a page. Addresses with a slash
at the end or two in a row are sent on to the plain one with status 308.

## Parameters from the address

A page's arguments come from the address: from its path, and from the query string for the others. `/products/mug?tab=reviews` calls
`ProductPage("mug", "reviews")`.

Write types, and values are converted:

```elixir
# ui/pages/orders.lynx
def Orders(page :: integer \\ 1, open :: boolean \\ false) do
  <p>Page {page}{if open, do: ", open orders only"}</p>
end
```

| Address | Arguments |
| --- | --- |
| `/orders` | `1`, `false` |
| `/orders?page=3&open=true` | `3`, `true` |
| `/orders?page=x` | `1`, `false`: in the query string, a value that doesn't fit counts as missing |

In the path, a value that doesn't fit means the route doesn't match: with `def Index(id :: integer)`, `/users/abc` is a 404.

| Type | Accepts in an address |
| --- | --- |
| `integer` | `42`, `-1`, without leading zeros |
| `float` | `1.5`, `2.0` |
| `boolean` | `1`, `true`, `on`, `yes`, `0`, `false`, `off`, `no` |
| `string`, or no type | the text as it is |

> Anybody can type an address. A page with `is_admin \\ false` among its arguments is an admin page for whoever adds
> `?is_admin=true`. Take such things from the session.

## Layouts

`ui/pages/layout.lynx` with a component named `Layout` wraps every page:

```elixir
# ui/pages/layout.lynx
def Layout(children) do
  Page.title("Tea House")
  Page.head(~s(<link rel="stylesheet" href="/style.css">))

  <div class="app">
    <nav>
      <a href="/">Home</a>
      <a href="/about-us">About</a>
    </nav>
    {children}
  </div>
end
```

A folder can have a layout of its own. It goes inside the one above it: `ui/pages/blog/layout.lynx` wraps the pages of the blog, and
`ui/pages/layout.lynx` wraps that. Pages made with `@route` outside `ui/pages/` get the outermost layout.

A layout only gets `children`. It stays on the page while the visitor moves between pages that share it, with the state of its
islands. `@auth` on a layout guards every page in it: see [Auth and Middleware](auth-and-middleware.md#guards).

## Title, head and status

| Call | Does |
| --- | --- |
| `Page.title("...")` | Sets the title. The page's wins over its layout's, so a layout can set a default |
| `Page.meta("description", "...")` | Adds a `<meta>` tag, escaped. Names such as `og:title` become `property` |
| `Page.head("<link ...>")` | Adds HTML to the head as it is. The same text twice is added once |
| `Page.status(410)` | Sets the HTTP status |
| `Page.redirect("/login")` | Stops and sends the visitor on. `status: 301` changes the status from 302 |
| `Page.not_found()` | Stops and shows the 404 page |
| `Page.path()` | The address of the request, without the query string |
| `Page.url("ProductPage", %{"slug" => "mug"})` | The address of a page: `/products/mug` |

`Page.title`, `Page.head` and `Page.redirect` may read state. The browser then follows it:

```elixir
# ui/pages/inbox.lynx
def Inbox() do
  unread = state(3)
  Page.title("Inbox (#{unread})")

  <main>
    <button onClick={fn -> unread = max(0, unread - 1) end}>Mark one as read</button>
  </main>
end
```

A redirect to another site is refused, so that an address in a link can't send your visitors away:

```text
Refused cross-site redirect to "https://example.com" (pass external: true to allow)
```

Pass `external: true` when you mean it.

An `RpcError` raised while a page renders answers with its status: 404 shows the 404 page, 401 sends the visitor to the login page, and any other shows its message. So `Note.find_or_fail!(id)` and `Auth.authorize!("admin")` work in pages too.

A page that nothing sets a title for has the app's name: `name` in `lyn.json`, else `APP_NAME`, else the folder's name.

## The 404 page

`ui/pages/not_found.lynx` with `def NotFound()` is shown for unknown addresses and after `Page.not_found()`, with status 404 and in the
outermost layout:

```elixir
# ui/pages/not_found.lynx
def NotFound() do
  Page.title("Not found")

  <main>
    <h1>We don't have that</h1>
    <p>There is nothing at {Page.path()}.</p>
  </main>
end
```

## Navigation

With `"navigation": "spa"` in `lyn.json`, the default, a click on a link to another page of the app fetches the page and swaps only what
changed. Layouts, their islands and `context()` values stay. The address, the title, the scroll position and the back button work as with
ordinary page loads, and everything still works without JavaScript.

With `"navigation": "mpa"`, links load the whole page. (`"ssr"`, its older name, works too.)

Swapping pages takes two scripts on every page, about 10 KB compressed, which the browser keeps. With `"mpa"`, a page without interactive components has no script at all.

A link is left to the browser when it has `target`, `download`, `rel="external"` or `data-reload`, when it goes to another site, or when the
visitor holds a key to open a new tab. Add `data-reload` to links to files and to parts of your site that Lyn doesn't serve.

A page is fetched ahead while the mouse rests on its link. A link that changes something when it is opened must not be: write it as a
button that calls the server, or add `data-no-prefetch`.

The link to the current page gets `aria-current="page"`. Use it to highlight it:

```css
nav a[aria-current="page"] { font-weight: 600; }
```

### From code

`navigate()` goes to a page from an event handler:

```elixir
def SortLinks() do
  <p>
    <button onClick={fn -> navigate("/orders") end}>Orders</button>
    <button onClick={fn -> navigate("/orders?page=2", replace: true) end}>Second page</button>
    <button onClick={fn -> navigate("/login", reload: true) end}>Sign in</button>
    <button onClick={fn -> navigate("/orders?tab=open", shallow: true) end}>Open</button>
  </p>
end
```

| Option | Meaning |
| --- | --- |
| `replace: true` | Replaces the entry in the browser's history instead of adding one |
| `reload: true` | Loads the page in full. Use it after signing in or out, so that the layout is rendered again |
| `shallow: true` | Changes the address only. Nothing is fetched |
| `title: "..."` | With `shallow`, the new title |
| `sameOrigin: true` | Refuses addresses of other sites. Use it when the address comes from the visitor |

On `window`, `lyn:navigate` fires before a page changes (calling `preventDefault()` stops it), `lyn:navigated` after it, and `lyn:popstate` when
the visitor goes back or forward. While a page is being fetched, `<html>` has the attribute `data-lyn-loading`:

```css
html[data-lyn-loading] { cursor: progress; }
```

## Static files

Files in `public/` are served with a content type from their extension and may be cached for an hour. To make a browser fetch a changed file
at once, change its address: `/style.css?v=2`.

## Common mistakes

| What you see | Why |
| --- | --- |
| 404 for a new file | The component's name doesn't match the file's: `lynx list` shows the pages that were found |
| A page is found, but at an address with `{...}` at the end | An argument without a default becomes part of the address. Give it one, or use `@route` |
| `Missing required path parameter 'slug' for page ...` | `Page.url` needs every part of the address |
| The name in the layout is still there after signing out | The layout stayed. Use `navigate("/", reload: true)` |
