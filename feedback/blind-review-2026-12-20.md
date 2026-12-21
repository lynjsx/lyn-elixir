# Blind security review — lyn-elixir v0.2.0 (2026-12-20)

Black-box pentest of the six demo apps (site, board, forum, kanban, roster, coop) run in
**production mode** on localhost:8401–8406, each with its own distinct `APP_KEY`. A single
blind agent (no source, no binaries — HTTP only; every finding backed by a curl reproducer).
Full agent report with reproducers: `/Volumes/1tb_External/lyn-scratch/blind-elixir/agent/report.md`.

Each finding below was **verified against the source afterward** (the reviewer could read it; the
agent could not). Severities are the verified ones.

## Framework baseline: HELD — no framework-level vulnerability

Confirmed working across all apps, black-box:
- **CSRF**: layered — `X-Lyn-Rpc` header required + Origin check + Content-Type enforcement + `SameSite=Lax`.
- **Session**: server-side invalidation on sign-out (no token replay), random ids regenerated at sign-in,
  cookies `HttpOnly` + `Secure` (prod) + `SameSite=Lax`.
- **XSS**: strong output encoding; markdown escapes HTML and rejects `javascript:`/`data:`; stored content
  escaped in both HTML and JSON contexts. No reflected or stored XSS found.
- **SQLi**: parameterized; injection probes return clean empty results, no errors.
- **Path traversal**: uploads sanitize to basename, opaque numeric download ids, extension allowlist rejects
  html/svg/js/php, 6 MB cap → 422, `Content-Disposition: attachment` + `nosniff`.
- **Open redirect**: `next`/redirect params normalized; external/js targets fall back to `/`.
- **Input robustness**: malformed/oversized/wrong-type input → clean 400/404/422, zero 500s, no stack traces.
- **Headers**: full security-header set; no server/version banner.
- **Authorization**: forum (guest/member/mod/admin) and coop (board/staff/admin gates, loan-repay ownership
  scoping, negative/overdraft rejection) all enforced server-side.

The kanban/roster "every guest is auto-admin" behavior is intentional demo onboarding and was excluded
from the auth findings by the brief.

## Findings — all demo-app logic/design, none in the framework

### F-1 (High) — coop: password-less role assumption reachable in production
`Coop.Ui.Actions.Auth.switch_demo(email)` → `Store.quick_demo_login/1` establishes a full session for any
member **with no password and no demo/production gate**. A cold anonymous caller can POST
`switch_demo(["elena@coop.local"])` and act as Board Chair (post dividends, board loan decisions).
Rendered in the UI behind a "Quick Role Switcher (Demo)" card, but the RPC itself is ungated in a
production build of a real-auth app — it nullifies coop's entire login/role model.
*Verified*: `auth.lynx:114` + `store.lynx quick_demo_login` — no `LYN_ENV`/demo check anywhere on the path.
**Fix**: gate `switch_demo`/`quick_demo_login` behind a demo-only flag (refuse in production), as other ports do.

### F-2 (High) — coop: a plain member mints funds into their own savings
`deposit_savings/5` blocks depositing to *another* member (`actor != target and not staff/director`) but a
member depositing to **themselves** passes the guard, and there is no funding source — it simply credits the
target balance field and bumps `treasury.cashOnHand`. carla (member) credited herself ₱500,000
(19,800 → 519,800). (Balance restored after confirming.)
*Verified*: `store.lynx deposit_savings` — self-deposit branch has no cash-in/payment precondition.
**Fix**: a member-initiated deposit must record an actual inbound cash/transfer source (or be staff-only);
don't treat a self-deposit as free balance creation.

### F-3 (Medium) — coop: every member's PII served to any member
`get_dashboard_data/1` returns `allMembers` (all active members) via `sanitize_member/1`, which only strips
`passwordHash` — so phone, home address, monthly salary, and all balances are disclosed to any plain member.
*Verified*: `store.lynx:130` (`sanitize_member` = `Map.delete(m, "passwordHash")`), `store.lynx:1721` inside
`get_dashboard_data`.
**Fix**: scope the dashboard to the current member; for the transfer-picker roster expose only id + display name.

### F-4 (Low) — login throttle is weak/bypassable
Forum **does** have a lockout (5 failures / 60 s → 429), but it is **session-keyed**
(`Session.get("login_fails")`), written before auth — a caller that discards the session cookie between
attempts never accumulates a count, so password guessing is effectively unlimited. (Correction to the agent's
"no rate limiting": the mechanism exists but is trivially bypassed.) coop's `sign_in` has no throttle.
*Verified*: `forum/app/auth.ex:89–104`.
**Fix**: key the limiter on `login`/IP (the framework's `@rate_limit by: :email` does this), not the session.

### F-5 (Low, info) — RPC arity errors leak function signatures
Malformed arg counts surface messages like `Too few arguments for ...save_roles(): expected at least 6`.
Framework behavior; low value to an attacker but it reveals internal signatures.
**Fix (framework, optional)**: return a generic 400 for arity/shape mismatches in production.

### F-6 (Low, hardening) — default CSP has no `script-src`/`default-src`
Framework default CSP sets `base-uri`/`object-src`/`frame-ancestors` but no script/default policy, so there's
no XSS-mitigation layer behind the (solid) output encoding. Not exploitable given encoding.
**Fix**: demos could opt into a `script-src 'self'` CSP (as applied in the lyn-rust review).

## Not reported (by design / out of scope)
- kanban/roster guest auto-admin — intentional demo onboarding (brief excluded it).
- Minor test residue left in demo data: a few uploaded attachments + one comment on kanban task 1, a benign
  0% dividend post on coop; coop carla balance restored to 19,800.
