# Auth, Sessions, OAuth, Middleware & Granular RBAC

## Password Hashing & Sessions

- Passwords use native Erlang `:crypto.pbkdf2_hmac(:sha256, ...)` with **600,000 iterations**, 16-byte CSPRNG salts, bounded iteration validation, constant-time comparison, timing-safe dummy hashes, and automatic rehash-on-login.
- Sessions rotate IDs on login/logout, set `HttpOnly`, `SameSite=Lax`, and `Secure` (on HTTPS), and include synchronizer CSRF tokens (`Session.csrf_token/0`).
- Stateless HMAC tokens (`Auth.issue_token/2`, `Auth.verify_token/2`) enforce `typ`, `aud`, `exp`, `nbf`, `iat`, 30s leeway, and revocation checks by default (H-06).

## OAuth 2.0 (PKCE S256)

Built-in providers: `github`, `google`, `discord`, `microsoft`, plus custom providers via `OAuth.register_provider/2`. Uses PKCE S256, signed `typ: lyn-oauth-state` cookies, single-use state replay rejection (H-07), and strict verified-email extraction.

## Middleware & Security Headers

- `Lyn.Http.SecurityHeaders` runs by default on every `Lyn.Http.App` (`X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy`, `Cross-Origin-Opener-Policy`, HTTPS `Strict-Transport-Security`).
- `Lyn.Http.Cors` refuses combining `allowed_origins: ["*"]` with `allow_credentials: true` (H-09).
- Per-handler attributes (`@auth`, `@permission`, `@rate_limit`, `@middleware`) apply uniformly across Pages, Endpoints, and RPCs.

## Granular RBAC (`Lyn.Permissions`)

Backed by 7 SQL tables (`lyn_permission_objects`, `lyn_roles`, `lyn_role_permissions`, `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`, `lyn_user_roles`):

- Supports exact keys (`tasks.create`), wildcards (`*`, `tasks.*`, `reports:*`), and OR expressions (`tasks.edit|tasks.admin`).
- Enforced server-side via `@permission "tasks.create"` and `is_allowed("tasks.create")`, mirrored in JSX via `<button permission="tasks.create">`, and manageable visually in `/_lyn/admin` under **Roles & Permissions**.
