# Application Admin Console (`/_lyn/admin`)

Mount a full-featured, production-ready Application Admin Console on any `Lyn.Http.App`:

```elixir
app =
  Lyn.Http.App.new(project)
  |> Lyn.Http.App.admin(
    title: "Kanban Admin",
    ability: "admin.access",
    allow_loopback_dev: true
  )
```

## Discovering Admin Actions

Annotate any `.lynx` endpoint or server function with `@admin`, or register Elixir functions programmatically via `Lyn.Admin.group/2` and `Lyn.Admin.register/3`:

```elixir
@route "/api/admin/kpis"
@admin group: "overview", label: "KPIs", display: "stats", icon: "chart", order: 1
def admin_kpis() do
  %{"Total Tasks" => 42, "Completed" => 18}
end
```

## 9 Built-In Typed Renderers

`table`, `stats`, `chart`, `form`, `action`, `kv`, `csv-import` (with RFC-4180 client preview & dry-run), `log`, and `json` — plus per-tab Docs, a 9-guide Documentation Dock, and a 4-tab **Roles & Permissions** RBAC manager (Roles, User Groups, Permission Objects, and Effective Access Inspector).

## Security

- **Fail-closed in production**: refuses unauthenticated access when `LYN_ENV=production` without configured auth (`guard`, `ability`, `authenticate`, or `LYN_ADMIN_PASSWORD_HASH`).
- Login endpoint rate-limited (`10 attempts / 60s`), `X-Lyn-Admin: 1` CSRF header enforced, and `/api/dev-login` strictly limited to non-production loopback.
