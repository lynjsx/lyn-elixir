# Auth, Sessions and Middleware

## Sign in

Lyn looks users up in a table, checks their password and remembers them in a session. Tell it about the table in the bootstrap file:

```elixir
# app/boot.exs
Lyn.Auth.configure(table: "users", login_redirect: "/login")
```

A sign-in page needs one server function:

```elixir
# ui/pages/login.lynx
@rate_limit max: 5, decay: 60
def sign_in(email :: string, password :: string) do
  if Auth.attempt(%{"email" => String.downcase(email), "password" => password}) do
    true
  else
    raise RpcError.new("Wrong email or password", 401)
  end
end

def sign_out() do
  Auth.logout()
end

def Login() do
  email = state("")
  password = state("")
  error = state("")

  submit = fn e ->
    e.preventDefault()

    try do
      sign_in(email, password)
      navigate("/account", reload: true)
    rescue
      e -> error = e.message
    end
  end

  <form onSubmit={submit}>
    <input type="email" value={email} onInput={fn e -> email = e.target.value end} autocomplete="username" />
    <input type="password" value={password} onInput={fn e -> password = e.target.value end} autocomplete="current-password" />
    <button>Sign in</button>
    <p class="error">{error}</p>
  </form>
end
```

`reload: true` loads the next page in full, so that the layout knows about the visitor.

`Auth.attempt` takes the password and one or more columns to find the user by. It takes as long for an unknown email as for a wrong password, so nobody can find out who has an
account.

Store passwords with `Auth.hash`:

```elixir
def register(name :: string, email :: string, password :: string) do
  clean =
    validate!(%{"name" => name, "email" => String.downcase(email), "password" => password}, %{
      "name" => "required|max:80",
      "email" => "required|email|unique:users,email",
      "password" => "required|min:10"
    })

  id = db("users") |> Query.insert_get_id(%{clean | "password" => Auth.hash(clean["password"])})
  Auth.login(db("users") |> Query.find(id))
  true
end
```

Hashing is slow on purpose: 600,000 rounds of PBKDF2-HMAC-SHA256, a good part of a second. `Auth.attempt` renews a hash that was made with another number of rounds.

| Function | |
| --- | --- |
| `Auth.user()` | The user's row without the password, or `nil` |
| `Auth.id()`, `Auth.check?()`, `Auth.guest?()` | |
| `Auth.attempt(map)` | Signs in and returns `true`, or returns `false` |
| `Auth.login(user)` | Signs in without a password. `user` is a map with string keys |
| `Auth.logout()` | Ends the session |
| `Auth.hash(text)`, `Auth.verify(text, hash)` | |
| `Auth.can?("admin")` | See [Abilities](#abilities) |
| `Auth.authorize!("admin")` | Raises an `RpcError`: 401 for guests, 403 for others who may not |

| Option of `Auth.configure` | Default |
| --- | --- |
| `table`, `id_column`, `password_column` | `"users"`, `"id"`, `"password"` |
| `login_redirect` | `"/login"`: where guests go who open a guarded page |
| `user_resolver: fn id -> ... end` | Loads the user yourself, for example from another service |
| `current_user_resolver: fn -> ... end` | Finds out who is asking without Lyn's session |
| `secret` | `APP_KEY` |

The user's row is read once for each request, so a changed role counts at once.

## Guards

Put an attribute above a page, an endpoint or a server function:

```elixir
# ui/pages/account.lynx
@auth
@rate_limit max: 30, decay: 60
def change_name(name :: string) do
  clean = validate!(%{"name" => name}, %{"name" => "required|max:80"})
  db("users") |> Query.where("id", Auth.id()) |> Query.update(clean)
  clean["name"]
end

@auth
def Account() do
  <h1>Hello {Auth.user()["name"]}</h1>
end
```

| Attribute | Lets through |
| --- | --- |
| `@auth` | Signed-in visitors |
| `@auth "admin"` | Those with an [ability](#abilities) |
| `@auth ability: "admin", redirect: "/staff/login"` | The same, with another page to send guests to |
| `@permission "orders.refund"` | Those with a [permission](admin.md#permission-objects) |
| `@rate_limit max: 5, decay: 60` | Five requests in 60 seconds from one address |
| `@rate_limit max: 5, decay: 60, by: :email` | Five for each value of the argument `email` |
| `@middleware MyApp.OnlyMondays` | What your [middleware](#middleware) lets through |

| Refused | A page | An endpoint or a server function |
| --- | --- | --- |
| Not signed in | Sends the visitor to the login page | 401 `Unauthenticated` |
| Not allowed | 403 | 403 |
| Too many requests | 429 | 429, with `Retry-After` and `retryAfter` in the answer |

Several `@rate_limit` lines count separately. `key: "login"` makes functions share one counter.

What guards don't do:

- They check requests from outside. When your own code calls `list_orders()` while a page renders, nothing is checked: guard the page as well.
- A guard on a page doesn't cover the server functions in its file. Each can be called on its own, so each needs its own.
- A guard on a layout covers the pages inside it, and no server functions.
- `@auth` on an ordinary component has no effect. `@permission` has: those who lack it don't get the component.

## Abilities

`Auth.can?("edit_post")` asks a gate, if there is one with that name, and the [permissions](admin.md#permission-objects) otherwise. Define gates in the bootstrap file:

```elixir
Lyn.Auth.define_gate("admin", fn user -> user["role"] == "admin" end)
Lyn.Auth.define_gate("edit_post", fn user, post -> user["id"] == post["user_id"] end)
```

```elixir
def save_post(id :: integer, title :: string) do
  post = db("posts") |> Query.find(id) || raise RpcError.new("No such post", 404)
  Auth.authorize!("edit_post", [post])

  db("posts") |> Query.where("id", id) |> Query.update(%{"title" => title})
  title
end
```

A gate must return `true` itself. `nil`, or a row, is a no.

## Sessions

A session belongs to one browser and lasts a day after it was last written to. Its data stays in the server's memory, and the browser gets a random id in a cookie:

```elixir
def visit() do
  count = Lyn.Auth.Session.get("visits", 0) + 1
  Lyn.Auth.Session.put("visits", count)
  count
end
```

| Function | |
| --- | --- |
| `Session.get(key, default)`, `put(key, value)`, `forget(key)`, `has?(key)` | |
| `Session.flash(key, value)`, `Session.get_flash(key)` | A value that is gone once it is read, such as a message after a redirect |
| `Session.regenerate()` | A new id, with the same data. Signing in does this |
| `Session.invalidate()` | Throws the data away |
| `Session.csrf_token()`, `Session.verify_csrf(token)` | For forms that you protect yourself |

`alias Lyn.Auth.Session` gives the short name. Set these in the bootstrap file: `Session.configure(cookie_name: "shop", ttl: 7 * 86_400)`.

The cookie is `HttpOnly` and `SameSite=Lax`, and `Secure` over HTTPS and in production.

> Sessions are gone when the server restarts, and a second server doesn't know them. With several nodes, send each visitor to the same one, or use [tokens](#tokens).

## Tokens

For mobile apps, other servers, or an app on several nodes, a signed token says who is asking:

```elixir
@route "/api/token", method: :post
@rate_limit max: 5, decay: 60, by: :email
def make_token(email :: string, password :: string) do
  user = db("users") |> Query.where("email", email) |> Query.first()

  if user && Auth.verify(password, user["password"]) do
    claims = %{"id" => user["id"], "name" => user["name"], "role" => user["role"]}
    %{"token" => Auth.issue_token(claims, type: "access", ttl: 3600)}
  else
    raise RpcError.new("Wrong email or password", 401)
  end
end
```

Turn token sign-in on in the bootstrap file. `Auth.user()` and the guards then take the visitor from `Authorization: Bearer <token>`, or from a cookie named `lyn_token`:

```elixir
Lyn.Auth.use_stateless_token()
```

It replaces sign-in by session for the whole app. `Auth.user()` is then what is in the token: a changed role counts when the next token is made.

```elixir
@auth "admin"
def end_tokens(user_id :: integer) do
  Auth.revoke_user_tokens(user_id)
end

@auth
def forget_me() do
  Auth.logout()
end
```

`Auth.revoke_user_tokens(id)` ends all tokens a user has so far, for example after a new password. `Auth.logout()` ends the one in use. Put `@auth` on the function that calls it: without it, nothing has
read the token yet, and `logout` ends nothing.

`Auth.issue_token(map, ttl: 600)` and `Auth.verify_token(token)` also work on their own, for a link in a mail. `verify_token` gives the map, or `nil` for a token that was changed, has
expired or has another `type` or `audience`. Tokens are signed, not encrypted: anybody who has one can read it.

Signing needs `APP_KEY`:

```text
The token signing secret (APP_KEY) is not configured
The token signing secret (APP_KEY) must be at least 32 bytes in production (got 6)
```

## Sign in with another service

GitHub, Google, Discord and Microsoft are known. Register your app there, with the address of the callback, and configure it:

```elixir
alias Lyn.Auth.OAuth
alias Lyn.Config.Env

OAuth.configure("github", %{
  client_id: Env.get("GITHUB_ID"),
  client_secret: Env.get("GITHUB_SECRET"),
  redirect_uri: "https://example.com/auth/github/callback"
})
```

```elixir
# ui/api/github.lynx
alias Lyn.Auth.OAuth

@route "/auth/github"
def github_start() do
  OAuth.redirect("github")
end

@route "/auth/github/callback"
def github_callback(request :: Request) do
  profile = OAuth.handle_callback("github", request.query, request.cookies)
  if is_nil(profile.email), do: raise(RpcError.new("Please verify your email at GitHub first", 403))

  db("users")
  |> Query.upsert(%{"email" => profile.email, "name" => profile.name || profile.email, "password" => "-"}, ["email"], ["name"])

  Auth.login(db("users") |> Query.where("email", profile.email) |> Query.first())
  Response.redirect("/account") |> Response.add_cookie(OAuth.clear_state_cookie("github"))
end
```

`profile` has `provider`, `id`, `name`, `email`, `unverified_email`, `avatar`, `access_token`, `refresh_token` and `raw`. `email` is only there when the service says that it is verified.
Never sign somebody in by `unverified_email`: anyone can type any address there. Microsoft's addresses are always unverified.

`handle_callback` raises when the answer doesn't belong to a sign-in that this browser began. Other services: `OAuth.register_provider("name", %{authorize_url: ..., token_url: ..., user_url: ..., default_scopes: [...]})`.

## Middleware

A middleware sees every request before your code, and every answer after it. It is a function, or a module with `call/2`:

```elixir
defmodule MyApp.RequestId do
  alias Lyn.Http.Response

  def call(request, next) do
    id = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    next.(request) |> Response.with_header("X-Request-Id", id)
  end
end
```

Return an answer without calling `next` to stop the request there. `{MyApp.RequestId, options}` calls `call/3` with the options.

Add it to the app in your own [server script](getting-started.md#production). The first one added is the outermost:

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.use_middleware(MyApp.RequestId)
  |> Lyn.Http.App.use_middleware(fn request, next -> next.(request) end)
```

`lynx serve` has no setting for it. To run one under `lynx serve` as well, use `@middleware MyApp.RequestId` above a page, an endpoint or a server function: the module has to be loaded by the
bootstrap file.

Middleware doesn't run for Studio and hot reloading.

### CORS

For an API that browsers on other sites may call:

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.use_middleware(Lyn.Http.Cors.new(allowed_origins: ["https://app.example.com"], allow_credentials: true))
```

| Option | Default |
| --- | --- |
| `allowed_origins` | `["*"]` |
| `allowed_methods` | `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` |
| `allowed_headers` | `Content-Type`, `Authorization`, `X-Lyn-Rpc`, `X-CSRF-Token` |
| `allow_credentials` | `false`. With `["*"]`, `true` raises |
| `max_age` | `600` seconds |

### Security headers

Every answer gets a set of headers, listed in [Security](security.md#headers). Change them with a middleware; `""` leaves one out:

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.use_middleware(
    Lyn.Http.SecurityHeaders.new(%{
      "Content-Security-Policy" => "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'",
      "Cross-Origin-Opener-Policy" => ""
    })
  )
```

An answer that sets such a header itself keeps its own.

## Common mistakes

| What you see | Why |
| --- | --- |
| The header still says "Sign in" after signing in | The layout stayed on the page. Use `navigate("/", reload: true)` |
| You are signed out after each restart of the server | Sessions live in memory |
| Signing in works, but the next page doesn't know you, in production without HTTPS | The cookie is `Secure` there. Use HTTPS, or `SESSION_SECURE_COOKIE=false` for a test |
| Everyone shares one rate limit | Behind a proxy all requests come from its address. List it in `LYN_TRUSTED_PROXIES` |
| `Auth.user()` has no `"id"` | Pass the whole row to `Auth.login`, with string keys |
| `Middleware MyApp.RequestId does not export call/2` | The module isn't loaded: compile it in the bootstrap file |
