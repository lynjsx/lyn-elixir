# File-Based Pages, Layouts & SPA Navigation

## Directory Routing

Files inside `ui/pages/` map automatically to URLs:

| File | Route |
|---|---|
| `ui/pages/index.lynx` | `/` |
| `ui/pages/about.lynx` | `/about` |
| `ui/pages/products/detail.lynx` + `@route "/products/{slug}"` | `/products/{slug}` |
| `ui/pages/layout.lynx` (`def Layout(children)`) | Wraps all pages in that folder and subfolders |
| `ui/pages/not_found.lynx` (`def NotFound()`) | 404 handler wrapped in root layout |

## Page Metadata & Redirects

```elixir
@route "/products/{slug}"
def ProductDetail(slug :: string) do
  item = find_product(slug)
  if is_nil(item), do: Page.not_found()

  Page.title("#{item["name"]} — Store")
  Page.meta("description", item["summary"])
  Page.head("<link rel=\"stylesheet\" href=\"/store.css\">")

  <article><h1>{item["name"]}</h1></article>
end
```

## Navigation Modes

Configure `"navigation"` in `lyn.json`:
- `"spa"` (default): Soft client-side navigation preserving persistent layouts and scrolling.
- `"mpa"`: Full page loads.

Cross-origin redirects in reactive `Page.redirect()` are blocked by default unless explicitly marked `external: true` (H-25).
