# Components & Reactivity (`.lynx`)

## Static vs. Interactive Islands

- **Static components** (no `state()`, `context()`, `live()`, `call()`, or `on*` handlers) render pure HTML on the server and ship **0 bytes of JavaScript** to the browser.
- **Interactive islands** compile their reactive expressions and event handlers to minimal JS targeting `window.__lyn`, hydrating in place with zero virtual-DOM takeover of surrounding static markup.

## Component Syntax

PascalCase `def Name(props...)` defines a JSX component; lowercase `def fn_name(args...)` defines a server function (automatically callable via RPC):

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

## Security Guarantees

- **H-24 (`sendOnly`)**: The compiler statically computes which captured server props/subkeys browser JS actually reads and strips everything else before serializing `<script data-pe-state>`.
- **H-25**: Compile-time rejection of lowercase `onclick={}`, `srcdoc={}`, `{...spread}`, duplicate attributes, and `html={}` with children; runtime URL/srcset sanitization blocks `javascript:`, `vbscript:`, `data:text/html`, and `data:image/svg+xml`.
- **H-26**: Browser stdlib (`runtime/dist/elixir.json`) guards dynamic property access (`ex_get`, `map_put`) against `__proto__`, `constructor`, and `prototype`.
- **H-27**: Embedded `<script data-pe-state>` JSON escapes `<`, `>`, `&`, `'`, U+2028, U+2029, and invalid UTF-8 sequences.
