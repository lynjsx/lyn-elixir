# Lyn Studio (`/_lyn/studio`)

Lyn Studio is the built-in developer cockpit enabled by `Lyn.Http.App.hot(app)` (or `./bin/lynx serve`).

## 7 Live Developer Panels

1. **Overview** — Runtime stats, `.lynx` file counts, masked `.env` entries, DB summary, last compile timing.
2. **Routes & RPCs** — Every file-based page, `@route` endpoint, server RPC, parameter types, and declarative guards.
3. **Middleware & Security** — Global pipeline, built-in security layers, and per-route `@auth` / `@permission` / `@rate_limit` matrix + dev user impersonation.
4. **Database & Migrations** — Table browser, row explorer, read-only SQL runner (`allow_write` opt-in), and migration runner/rollback.
5. **Queue** — Pending/running/failed job inspection, one-click work, retry, and forget.
6. **Request & SQL Profiler** — 80-entry ring buffer capturing timings, headers (redacted), queries, and errors.
7. **UI Kit & Diagnostics** — Browse/install built-in & remote UI Kit components and view compiler diagnostics.

## Security Hardening (H-01)

- Refused unconditionally when `LYN_ENV=production` or `APP_ENV=production`.
- Restricted to loopback raw peer IPs (`127.0.0.1`, `::1`) and loopback `Host` headers (blocks DNS rebinding).
- All `/_lyn/studio/api/*` endpoints require `X-Lyn-Studio: 1` and same-origin `Sec-Fetch-Site` / `Origin`.
