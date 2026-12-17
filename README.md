# Lyn Elixir (`lyn-elixir` · `.lynx`)

**Zero-dependency full-stack Elixir + JSX web framework** — a complete Elixir/BEAM port of [Lyn PHP (`phpeir`)](https://lynjsx.com/php) featuring `.lynx` reactive components, zero `async`/`await` direct server RPCs, realtime `live()` subscriptions (SQL/ETag/SSE/Redis/Mercure), durable background job queues with live progress, Cron scheduler, Local + AWS SigV4 S3/R2 storage, Mailer (SMTP STARTTLS/SMTPS, Resend/Postmark/Mailgun), OAuth 2.0 PKCE, ActiveRecord ORM, Granular RBAC Permission Objects, `--split` microservices with HMAC/Ed25519 + replay protection, built-in LSP 3.17 (`lynx lsp`), native BEAM SSE HMR, **Lyn Studio (`/_lyn/studio`)**, **Application Admin Console (`/_lyn/admin`)**, and all **7 standard showcase demo apps**.

Requires **Elixir 1.18+ / OTP 27+** and system `libsqlite3` (zero Hex dependencies, zero Node.js required to run apps).

```elixir
# ui/pages/index.lynx
@auth "member"
@rate_limit max: 60, decay: 60
def add_to_cart(sku :: string, qty :: integer) do
  count = (Lyn.Auth.Session.get("cart_count", 0) || 0) + qty
  Lyn.Auth.Session.put("cart_count", count)
  count
end

def ProductCard(sku, name, price) do
  qty = state(1)
  in_cart = state(0)
  total = qty * price

  <article>
    <h2>{name}</h2>
    <p>{qty} × {number_format(price, 2)} = <b>{number_format(total, 2)}</b></p>
    <button onClick={fn -> qty = max(1, qty - 1) end}>−</button>
    <button onClick={fn -> qty = qty + 1 end}>+</button>
    <button onClick={fn -> in_cart = add_to_cart(sku, qty) end}>Add to cart</button>
    {if in_cart > 0, do: <p>{in_cart} in your cart</p>, else: nil}
  </article>
end
```

---

## Quickstart

```bash
# Compile Elixir + native SQLite port driver
mix compile

# Run any standard showcase app with HMR, Studio (/_lyn/studio), and Admin Console (/_lyn/admin)
./bin/lynx serve examples/kanban --port=8080

# Scaffold a new project (presets: default, --minimal, --api, --saas)
./bin/lynx new my-app --saas

# Static diagnostics & route table
./bin/lynx check examples/kanban
./bin/lynx list examples/kanban

# Run Elixir ExUnit test suite + JS browser runtime test suite
mix test
node test/js/test_browser_js_runtime.mjs
```

---

## Highlights & Parity with Lyn PHP (`phpeir`)

- **`.lynx` JSX-in-Elixir Compiler**: Extracts JSX cleanly while parsing Elixir with `Code.string_to_quoted`, compiles components & server functions to native BEAM bytecode, compiles reactive state/derived expressions/Elixir pipes (`|>`)/`"#{...}"` interpolation/event handlers to minimal tree-shaken JS (`runtime/dist/elixir.json`), emits **0 bytes of component JS** on static pages, and builds inline V3 VLQ source maps in dev mode.
- **Full Common Hardening Baseline (H-01 to H-35)**: Default `SecurityHeaders` (CSP, COOP, XFO, nosniff, Referrer-Policy, HTTPS HSTS), strict CSRF/Origin/`Sec-Fetch-Site` enforcement on RPC/endpoints/Studio/Admin, loopback + DNS-rebinding guards on Studio/HMR, fail-closed production Admin, 32-byte production secret checks, PBKDF2-HMAC-SHA256 (600,000 iterations) with timing-safe dummy verification and rehash-on-login, bounded rate limiting, single-use replay-protected `ServiceAuth` (HMAC & Ed25519), H-25 URL/`srcset`/`srcdoc`/`on*` sanitization, H-26 prototype-pollution guards, H-27 embedded JSON escaping, H-28 SMTP smuggling + mandatory STARTTLS + cert verification, H-29 magic-byte upload sniffing & filename sanitization, H-30 symlink-contained storage & `0600`/`0700` files, and H-31 no-redirect TLS-verified outbound HTTP.
- **Lyn Studio (`/_lyn/studio`)**: Dark & light developer dashboard with 7 tabs (Overview + masked `.env`, Routes/RPC/Services/Playground, Account Impersonation + Middleware Audit Matrix, Database Browser + SQL Runner + Migrations + Queue Monitor, UI Kit + Online Explorer + CRUD Generator + Export/Install, Request & SQL Profiler, Diagnostics).
- **Application Admin Console (`/_lyn/admin`)**: Auto-discovers `@admin` endpoints/RPCs and `Lyn.Admin.register/3` handlers into grouped tabs with all **9 typed renderers** (`stats`, `table`, `chart`, `log`, `detail`, `form`, `import` CSV with RFC-4180 preview & template download, `action`, `custom`), built-in rate-limited login + Localhost Dev Quick Admin Sign-In, contextual Tab Docs, fixed 9-guide Documentation dock, and full **Granular RBAC** (`#rbac/roles`, `#rbac/groups`, `#rbac/permissions`, `#rbac/inspect`).
- **Native BEAM HTTP + SSE Server & Plug/Islands Integration**: Zero-dep concurrent `:gen_tcp` server with native push SSE for `/_lyn/hmr` and `/_lyn/live?stream=1`, plus `Lyn.Integration.Plug` & `Lyn.Integration.Islands`.

---

## Standard Demo Applications (`examples/`)

- `examples/kanban` — **SprintFlow**: Flagship HTML5 DnD Kanban board, WIP alerts, `call()` multipart uploads (`$progress`), durable Queue auto-balancer, queued Mailer digest, Cron schedule, Granular RBAC Roles/Groups/Permission Objects, and full `/_lyn/admin` (4 groups + CSV Import).
- `examples/roster` — **ShiftGrid**: Hospital shift roster, department/overtime filters, live updates, durable Queue payroll export, dark/light context, and `z_index_next(:modal)` modal.
- `examples/coop` — **BayaniCoop**: Cooperative balances, interactive loan calculator, officer approvals, and REST v1 API.
- `examples/forum` — **LynForum**: SQLite Q&A discussions, upvotes, search, and JSON API.
- `examples/site` — **Leaf & Elixir Tea House**: Multi-page SPA with shared `context("cart")` & `context("theme")` and a 0-byte-JS static About page.
- `examples/board` — **Minimal Sprint Board**: Composable `<Avatar>`, `<Pill>`, `<TaskCard>` board.
- `examples/app.lynx` — Single-file starter showcase.

MIT Licensed.
