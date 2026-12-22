# Hardening Baseline: Lyn Elixir (`lyn-elixir`)

Compliance matrix against the Lyn common hardening baseline (**H-01 to H-35**), verified by `test/hardening_baseline_test.exs` and `test/js/test_browser_js_runtime.mjs`.

**Totals:** 35 Met, 0 Gap, 0 N/A.

| # | Item | Status | Implementation |
|---|---|---|---|
| H-01 | Dev tools off in prod, loopback, Host check, same-site, before CORS | Met | `Lyn.Http.App.hot/2` & `studio/2` refuse production; `Studio.refuse_request/2` enforces Host, `Sec-Fetch-Site` and `Origin`, and `Lyn.Http.LocalVisitor` a loopback `raw_peer` and no forwarding header that names another computer, before middleware. `/_lyn/hmr` has the first three checks: it sends two fingerprints and nothing else. Source maps are only in pages for the visitors Studio lets in without a guard (`Studio.shows_source?/2`). |
| H-02 | Explicit production detection; no debug output in prod | Met | `Lyn.Config.Env.is_production?/0` (`LYN_ENV` then `APP_ENV` in `production`/`prod`); `ServerRegistry.debug?/0`, `ComponentRegistry.debug?/0`, `ErrorPage`, and Admin dev login all disabled in prod. |
| H-03 | No default secret; >= 32 bytes in production | Met | `Env.check_secret!/2` refuses empty secrets and secrets < 32 bytes in production for `Auth`, `OAuth`, `LocalDisk`, and `ServiceAuth`. |
| H-04 | Health endpoints don't disclose runtime versions | Met | API scaffold `/api/health` returns `%{"status" => "ok"}` only; server never emits `X-Powered-By`. |
| H-05 | Default security headers, overridable | Met | `Lyn.Http.SecurityHeaders` applied by default on `App` (COOP, CSP, XFO, nosniff, Referrer-Policy, Permissions-Policy, HTTPS-only HSTS). |
| H-06 | Body size, JSON depth, multipart parts, 413 | Met | `Server` rejects `Content-Length > max_bytes` with 413 before buffering; RPC/Endpoints enforce 1MB/50MB limits & JSON depth 64; `Request.parse_multipart` capped at 1000 parts. |
| H-07 | CSRF on state-changing requests | Met | RPC requires POST + `application/json` + `X-Lyn-Rpc: 1` + `Sec-Fetch-Site` + Origin vs Host; Endpoints block cross-site non-JSON bodies; Studio/Admin require custom headers + same-origin. |
| H-08 | No CR/LF/NUL in headers | Met | `Response.validate_headers!/1`, `Redirect`, `Outbound.validate_headers!/1`, and `Mail.Message` all reject CR, LF, and NUL. |
| H-09 | No open redirects | Met | `Pages.canonical_path/1` collapses `//` and encodes `\`; `Redirect.refuse_other_site!/2` blocks cross-host/scheme redirects unless `external: true`; browser `pageUrl(..., sameOrigin)` enforces parity. |
| H-10 | Static files: traversal, dotfiles, symlinks | Met | `App.serve_static/2` blocks `..`, `%2e%2e`, `\`, dotfiles (except `.well-known`), and symlink escapes via realpath containment. |
| H-11 | Session cookies hardened & rotated | Met | `Session` sets `HttpOnly; SameSite=Lax`, `Secure` in prod/HTTPS, CSPRNG IDs, rotates ID + CSRF on `regenerate/0`, invalidates server-side on `invalidate/0`. |
| H-12 | Client IP only from trusted proxies | Met | `Request.client_ip/2` walks `X-Forwarded-For` right-to-left only when `raw_peer` is in `LYN_TRUSTED_PROXIES`. |
| H-13 | Guards fail closed everywhere | Met | `Auth.can?/2`, `Permissions.allowed?/2`, `Attributes` (`@rate_limit`, `@auth`, `@permission`, `@middleware`) apply uniformly to Pages, Endpoints, and RPCs. |
| H-14 | Rate limiting bounded & on by default | Met | `RateLimiter` enforces `MAX_MEMORY_BUCKETS = 10_000` eviction + `0700` file store keyed on trusted client IP. |
| H-15 | Passwords hardened | Met | `Auth.hash/2` uses PBKDF2-HMAC-SHA256 (600,000 iterations), bounded iteration check (`100_000..2_000_000`), constant-time compare, dummy hash on unknown user, rehash on login. |
| H-16 | Constant-time compares & CSPRNG | Met | `:crypto.hash_equals/2` and `:crypto.strong_rand_bytes/1` used across all tokens, signatures, CSRF, and passwords. |
| H-17 | Purpose-bound expiring signed tokens | Met | `Auth` tokens require `typ`/`aud`/`exp`/`jti`; `OAuth` requires `typ: "lyn-oauth-state"`; `LocalDisk` signs `VERB:path:exp`. |
| H-18 | Service mesh signatures, window, replay | Met | `ServiceAuth` supports HMAC (`INTERNAL_SERVICE_KEY`) & Ed25519, 60s window + 30s leeway, body hash `bh`, default-on single-use `jti` replay cache, fresh token per `Mesh` retry. |
| H-19 | Live channels default-deny | Met | `Live.can_subscribe?/2` requires guard `=== true`; empty/32+ channels return 400; `Queue.job_guard/2` enforces owner auth. |
| H-20 | OAuth verified emails & single-use bound state | Met | `OAuthUser` separates verified `email` from `unverified_email` (Microsoft always unverified); state cookie bound to provider, expires in 10m, single-use ETS replay check. |
| H-21 | Mass assignment closed | Met | `Lyn.Db.Model` defaults to `guarded: ["*"]`, validates identifier names, and dispatches only explicitly declared `relations`. |
| H-22 | SQL identifiers & values | Met | `Db.quote_identifier!/2` enforces `^[A-Za-z_][A-Za-z0-9_]*\z` + NUL rejection; `SqlitePort` uses real `sqlite3_prepare_v2` + `sqlite3_bind_*` + real transactions/savepoints. |
| H-23 | Validation numeric sizing & unknown rules | Met | `Validator` sizes numeric-typed fields numerically, array fields only with `array` rule, and raises `ArgumentError` on unknown rules. |
| H-24 | RPC args typed, no extras, minimal state | Met | `ServerRegistry.bind_arguments!/3` strictly checks types and rejects unknown/extra args; `ComponentContext` projects captured props via `send_only`. |
| H-25 | URL attrs, srcset, srcdoc, on*, navigate() | Met | `Html.safe_url/2`, `JsxParser`, and `runtime/lyn.js` block `javascript:`/`vbscript:`/unsafe `data:`, check `srcset`, restrict `data:image/` to image attrs, and forbid dynamic `on*`/`srcdoc`. |
| H-26 | Prototype pollution defense | Met | `runtime/lyn.js` and `runtime/elixir.js` block `__proto__`, `constructor`, `prototype` on reads/writes/merges. |
| H-27 | Embedded JSON escaping & bad UTF-8 | Met | `ComponentContext.encode_safe_json/1` escapes `<`, `>`, `&`, `'`, U+2028, U+2029 and replaces invalid UTF-8 bytes with U+FFFD. |
| H-28 | SMTP hardening | Met | `SmtpTransport.data_section/1` normalizes bare CR/LF before dot-stuffing; STARTTLS mandatory for `:tls`; refuses plaintext AUTH; verifies TLS certs via `:ssl`. |
| H-29 | Upload sniffing & filename sanitization | Met | `UploadedFile` sniffs MIME from magic bytes, sanitizes via `safe_name/1`, blocks 52+ dangerous extensions, excludes SVG from `image/*`. |
| H-30 | Storage containment & file permissions | Met | `LocalDisk.resolve!/3` blocks `..` and symlink escapes; temp/log/revocation/ratelimit files use `0700` dirs and `0600` files. |
| H-31 | Outbound HTTP hardening | Met | `Outbound.request/3` disables redirects (`autoredirect: false`), enforces TLS peer + hostname verification, validates headers, and sets timeouts. |
| H-32 | SECURITY.md | Met | `SECURITY.md` at repo root with private GitHub reporting policy and scope. |
| H-33 | Dependabot | Met | `.github/dependabot.yml` configured weekly for mix, npm, and github-actions. |
| H-34 | .gitignore | Met | `.gitignore` excludes `.env`, `.env.*`, `*.pem`, `*.key`, `*.sqlite*`, `*.db`, `/storage/`, `/_build/`, `/cover/`. |
| H-35 | Dependency audit | Met | Zero runtime Hex dependencies (`mix.exs` `deps: []`); `runtime/` dev dependency `terser` audited with `npm audit` (0 vulnerabilities). |
