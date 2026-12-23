# Endpoints and Validation

`@route` above a lowercase function makes it an HTTP endpoint. What it returns is sent as JSON:

```elixir
# ui/api/notes.lynx
@route "/api/notes"
def list_notes(search :: string \\ "", limit :: integer \\ 20) do
  db("notes")
  |> Query.where("title", "LIKE", "%#{search}%")
  |> Query.order_by("id", "DESC")
  |> Query.limit(min(limit, 100))
  |> Query.get()
end

@route "/api/notes", method: :post
def create_note(title :: string, body :: string \\ "") do
  clean = validate!(%{"title" => title, "body" => body}, %{
    "title" => "required|string|max:120",
    "body" => "string|max:5000"
  })

  id = db("notes") |> Query.insert_get_id(clean)
  Response.json(db("notes") |> Query.find(id), 201)
end

@route "/api/notes/{id}", method: :delete
def delete_note(id :: integer) do
  if db("notes") |> Query.where("id", id) |> Query.delete() == 0 do
    raise RpcError.new("No such note", 404)
  end

  nil
end
```

```bash
curl localhost:8080/api/notes
curl -X POST localhost:8080/api/notes -H 'Content-Type: application/json' -d '{"title":"Buy tea"}'
curl -X DELETE localhost:8080/api/notes/1
```

`@route "/path"` answers GET. For others, add `method: :post`, `:put`, `:patch` or `:delete`. The file can be anywhere in your sources; `ui/api/` is
a habit, not a rule. A name can only be used once per folder: see [Components](components.md#functions-in-another-file).

Such a function is also a [server function](components.md#server-functions): handlers can call it by name.

## Arguments

Arguments are filled by name, from the path first, then:

| Method | From |
| --- | --- |
| GET, DELETE | the query string |
| POST, PUT, PATCH | the JSON body |

| Situation | Answer |
| --- | --- |
| A value doesn't fit the type | 400 `Invalid value for parameter 'limit'` |
| An argument without a default is missing | 400 `Missing required parameter 'title'` |
| A value in the path doesn't fit | The route doesn't match: 404, or 405 for methods other than GET |
| The body has a key that is also in the path | 400 `Body parameters cannot override URL path parameters` |
| Extra keys | ignored |
| A JSON body that isn't an object, or that is nested deeper than 64 levels | 400 |
| A body that isn't JSON | 415 `Unsupported Media Type`, see [The request itself](#the-request-itself) |

In a JSON body, types are strict: `"5"` is not an `integer`. In a query string everything is text, and is converted as in
[pages](pages.md#parameters-from-the-address).

## Answers

| Return | Sends |
| --- | --- |
| A map, a list, a string, a number | JSON, status 200 |
| `nil` | Nothing, status 204 |
| A model row, or a list of them | JSON without the `hidden` columns |
| `Response.json(data, 201)` | JSON with another status |
| `Response.text("ok")`, `Response.html("<p>hi</p>")` | Text or HTML |
| `Response.make(bytes, "application/pdf")` | Anything, with the content type you give |
| `Response.redirect("/login")` | Status 302. Another site raises an error, as in [pages](pages.md), unless you say `external: true` |

Headers go in a map at the end, or are added later:

```elixir
@route "/api/report.csv"
def report() do
  csv = "id,total\n1,9.50\n"

  Response.make(csv, "text/csv; charset=utf-8", 200, %{"Content-Disposition" => ~s(attachment; filename="report.csv")})
  |> Response.with_header("Cache-Control", "private, max-age=60")
end
```

JSON answers have `Cache-Control: no-store` unless you set it. `Response.add_cookie(response, text)` adds a `Set-Cookie` header.

### Streams

`Response.sse` takes a function that writes to the open connection, for server-sent events. `emit` returns `:ok` while the client is there:

```elixir
@route "/api/ticks"
def ticks() do
  Response.sse(fn emit ->
    Enum.reduce_while(1..5, :ok, fn n, _ ->
      case emit.("data: #{n}\n\n") do
        :ok -> Process.sleep(200); {:cont, :ok}
        _ -> {:halt, :gone}
      end
    end)
  end)
end
```


## The request itself

Name an argument `request`, or give it the type `Request`, to get the whole request:

```elixir
@route "/api/hooks/payments", method: :post
def payment_hook(request :: Request) do
  expected = :crypto.mac(:hmac, :sha256, env("PAYMENTS_SECRET", ""), request.body) |> Base.encode16(case: :lower)
  given = Request.header(request, "x-signature", "")

  if byte_size(given) != byte_size(expected) or not :crypto.hash_equals(given, expected) do
    raise RpcError.new("Bad signature", 401)
  end

  %{"received" => Request.json(request)["id"]}
end
```

| | |
| --- | --- |
| `request.method`, `.path`, `.uri`, `.body`, `.ip` | `body` is the raw text, `ip` the visitor's address |
| `request.query`, `.cookies`, `.headers`, `.form` | Maps with string keys. Header names are lowercase |
| `Request.header(request, name, default)` | One header, in any case |
| `Request.input(request, name, default)` | From the form, the JSON body, or the query string |
| `Request.json(request)` | The JSON body as a map, or `nil` |
| `Request.bearer_token(request)` | The token in `Authorization: Bearer ...` |
| `Request.file(request, name)` | An [uploaded file](uploads-and-storage.md) |

An endpoint that takes the request also accepts ordinary HTML forms:

```elixir
@route "/contact", method: :post
def contact(request :: Request) do
  clean = validate!(request.form, %{"email" => "required|email", "message" => "required|max:2000"})
  db("messages") |> Query.insert(clean)
  Response.redirect("/thanks", 303)
end
```

## Errors

| Raise | Answer |
| --- | --- |
| `RpcError.new(message, status, data)` | That status, `{"error": message, "data": data}` |
| `validate!` fails | 422, `{"error": first message, "errors": {"title": ["..."]}}` |
| Anything else | 500 `{"error": "Internal Server Error"}`. The development server sends the real message |

To see unexpected errors in production, give Lyn a function in the bootstrap file. Nothing is logged otherwise:

```elixir
require Logger

Lyn.Runtime.ServerRegistry.configure(
  logger: fn exception, where -> Logger.error("#{where}: #{Exception.message(exception)}") end
)
```

## Validation

`validate!(data, rules)` checks a map and returns only the keys that have rules. When something is wrong, the visitor gets a 422 with all messages:

```elixir
@route "/api/signup", method: :post
def signup(email :: string, password :: string, password_confirmation :: string, age :: integer | nil \\ nil) do
  validate!(
    %{"email" => email, "password" => password, "password_confirmation" => password_confirmation, "age" => age},
    %{
      "email" => "required|email|max:190",
      "password" => "required|min:10|confirmed",
      "age" => "nullable|integer|between:18,120"
    },
    %{"email.required" => "We need your email.", "password.min" => "Ten characters or more, please."}
  )
end
```

```json
{
  "error": "We need your email.",
  "data": { "errors": { "email": ["We need your email."], "password": ["Ten characters or more, please."] } },
  "errors": { "email": ["We need your email."], "password": ["Ten characters or more, please."] }
}
```

Values keep their type: a number that arrives as text stays text, also after the rule `integer`.

| Rule | Passes when the value |
| --- | --- |
| `required` | is there, and isn't empty |
| `nullable` | is `nil` or `""`; the other rules are skipped then |
| `sometimes` | is missing; the other rules are skipped then |
| `string`, `integer` (`int`), `numeric` (`float`), `boolean` (`bool`), `array` | is of that type. Numbers as text count. `array` takes lists and maps |
| `min:3`, `max:10`, `between:3,10`, `size:5` | has that size: a number's value, a text's length, a list's length. Next to `integer` or `numeric`, text counts as a number |
| `in:red,green`, `not_in:admin` | is, or isn't, one of these |
| `email`, `url`, `uuid`, `ip`, `date`, `json` | has that form. `url` takes `http` and `https`, `date` ISO dates with or without a time |
| `alpha`, `alpha_num`, `alpha_dash`, `slug` | has only letters; and digits; and `-` and `_`; a slug such as `green-tea` |
| `regex:/^[A-Z]{3}$/` | matches. A `\|` inside the slashes is fine |
| `accepted` | is `true`, `1`, `yes` or `on` |
| `confirmed` | equals the field with `_confirmation` at the end of its name |
| `same:other`, `different:other` | equals, or differs from, another field |
| `unique:users,email`, `unique:users,email,5` | isn't in that column yet, not counting the row with id 5 |
| `exists:projects,id` | is in that column |

A field without `required` may be left out or empty. An unknown rule raises, so a typing mistake can't switch a check off.

For rules of your own, give a list with functions in it. A function returns `:ok` or `{:error, message}`:

```elixir
@route "/api/slots", method: :post
def book(day :: string) do
  open = fn _field, value -> if value in ["mon", "tue"], do: :ok, else: {:error, "We are closed then."} end
  validate!(%{"day" => day}, %{"day" => ["required", "string", open]})
end
```

Check inside lists with `*`: `"items.*.sku" => "required|string"`. You get the list back with only the checked keys of each item. With a rule for the list itself as well (`"items" => "required|array"`), you get all of it, unchecked keys included.

`Validator.check(data, rules)` gives `{clean, errors}` without raising.

## Who may call

`@auth`, `@permission`, `@rate_limit` and `@middleware` go above the function, next to `@route`: see [Auth and Middleware](auth-and-middleware.md#guards).

A browser on another site can't post forms to your endpoints: a body that isn't JSON is refused with 403 when it comes from elsewhere, and JSON needs the permission that
[CORS](auth-and-middleware.md#cors) gives.

## Limits

| | Limit | Answer |
| --- | --- | --- |
| JSON and other bodies | 1 MB | 413 `Payload Too Large` |
| Uploads (`multipart/form-data`) | 50 MB | 413 |
| Parts in an upload | 1000 | the rest is ignored |

`Lyn.Runtime.ServerRegistry.configure(max_body_bytes: 4_000_000)` changes the first.
