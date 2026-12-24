# Security

What Lyn does by itself, and what is left to you.

## Left to you

1. **Guard every server function that browser code calls.** Those can be called by anyone, with any arguments, also by who was never shown the button. Put `@auth` or `@permission` above it, and check that the row it works on belongs to the visitor. A `def` that no component calls in the browser doesn't answer at `/_lyn/rpc`. See [Server functions](components.md#server-functions).
2. **Say who may open the admin console**, with `ability` or a password of its own. See [Admin](admin.md#in-production).
3. **Functions marked `@admin` are closed to everyone else**, unless you add `public: true`. One that has `@auth` or `@permission` is open to whom these let through.
4. **Know what the page holds.** Of a value that browser code reads, the page has the fields it reads by name, for visitors who can come to see them. Used as a whole, it is there as a whole. See [What the page holds](components.md#what-the-page-holds).
5. **Set `LYN_ENV=production` and a random `APP_KEY`** of 32 bytes or more.
6. **Use HTTPS**, through a reverse proxy, and tell Lyn about it with `LYN_TRUSTED_PROXIES`.

```elixir
def delete_note(id :: integer) do
  Auth.authorize!()
  deleted = db("notes") |> Query.where("id", id) |> Query.where("user_id", Auth.id()) |> Query.delete()
  if deleted == 0, do: raise(RpcError.new("No such note", 404))
  true
end
```

## Done for you

| Attack | What Lyn does |
| --- | --- |
| Scripts in text (XSS) | Text and attributes are escaped. Addresses such as `javascript:` become `about:blank`. `onclick={...}` and `srcdoc={...}` don't compile. Data in the page can't close its `<script>` |
| Requests from other sites (CSRF) | Server functions need a header that other sites can't send, and JSON. The `Origin` and `Sec-Fetch-Site` headers have to fit. Forms posted from elsewhere are refused |
| SQL injection | Values travel apart from the SQL. Names of tables and columns are checked |
| Too many fields | Models take only the columns you allow. `validate!` returns only the keys you named |
| Guessing passwords | 600,000 rounds of PBKDF2. The same time for unknown names. `@rate_limit` for your sign-in |
| Stolen or fixed sessions | Random ids that change at sign-in, and are stored as hashes. Signing out ends a session on the server. Cookies are `HttpOnly`, `SameSite=Lax`, and `Secure` in production |
| Open redirects | `Page.redirect` and `Response.redirect` refuse other sites, however the address is written, unless you say `external: true` |
| Line breaks in headers and mails | Refused |
| Paths such as `../../etc/passwd` | Refused in `public/` and in storage, through links too. Files that begin with a dot aren't served |
| Uploads that pretend | The type comes from the content. Stored files get a random name and a harmless ending |
| Large or deep requests | 1 MB, or 50 MB for uploads; JSON up to 64 levels deep |
| Requests that Lyn makes | Certificates are checked, redirects aren't followed. Addresses of this machine and of private networks are refused, also when a host name leads there, except those that you configured for services, storage and live hubs. A name is looked up once, and the request goes to the address that was checked |
| Errors | Visitors never read what an exception says. While developing, only one at your own computer does, with passwords masked |
| Development tools | Studio and hot reloading refuse to start in production. Studio, source maps and the console without a login are only for your own machine, and not for visitors of a tunnel or proxy that passes their address on. [Some pass on none](studio.md#tunnels-and-proxies) |

## Headers

Every answer has these, unless it sets its own:

| Header | Value |
| --- | --- |
| `X-Content-Type-Options` | `nosniff` |
| `X-Frame-Options` | `SAMEORIGIN` |
| `Referrer-Policy` | `strict-origin-when-cross-origin` |
| `Cross-Origin-Opener-Policy` | `same-origin` |
| `Permissions-Policy` | `camera=(), microphone=(), geolocation=()` |
| `Content-Security-Policy` | `base-uri 'self'; object-src 'none'; frame-ancestors 'self'` |
| `Strict-Transport-Security` | `max-age=31536000`, over HTTPS |

Change them as shown in [Auth and Middleware](auth-and-middleware.md#security-headers).

A policy that forbids inline scripts (`script-src 'self'`) stops interactive components, since their code is inline in the page. `script-src 'self' 'unsafe-inline'` allows them. There is no setting for nonces.

`Cross-Origin-Opener-Policy` cuts the tie to windows you open. If you sign people in through a popup, leave it out.

## Behind a proxy

Lyn sees the proxy's address as the visitor's, so all visitors would share one rate limit. Name your proxies:

```bash
LYN_TRUSTED_PROXIES=127.0.0.1,10.0.0.0/8
```

Then `X-Forwarded-For` counts, read from the right until an address that isn't a proxy of yours, and `X-Forwarded-Proto: https` marks a request as secure. From anybody else these headers are ignored. Make sure that the proxy sets them itself and drops
what visitors send.

## Secrets

- `APP_KEY` signs tokens, temporary file addresses and the OAuth cookie. In production, a key shorter than 32 bytes, or one that contains `changeme`, `replace-me`, `your-secret` or `example-secret`, is refused.
- `lynx new` writes a random one into `.env`, which only you can read, and keeps that file out of Git.
- Give each environment its own. Who has it can sign in as anybody when you use [tokens](auth-and-middleware.md#tokens).
- `INTERNAL_SERVICE_KEY` is for [services](microservices.md) and must be another one.

## In production

With `LYN_ENV=production`:

- Visitors get `500 Internal Server Error`, never an exception's text. `lynx start` writes them to the log, without the values that some of them carry. [Log them](endpoints.md#errors) your own way if you like.
- The session cookie is `Secure`.
- Mail has to have a transport, and the console a gate.
- `App.hot` and `App.studio` raise.
- `lynx start` refuses to run without an `APP_KEY`, with a file that doesn't compile, or with a middleware it can't find.

`APP_ENV` is read when `LYN_ENV` isn't set. A name that Lyn doesn't know, such as `staging`, means production too, and the log says so. Names for development, with none of this, are `development`, `dev`, `local`, `test` and `testing`.

## Report a problem

Please don't open a public issue for a vulnerability. `SECURITY.md` in the repository says how to report one.
