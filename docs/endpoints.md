# HTTP Endpoints, RPC & Validation

## Declarative REST Endpoints

Annotate any lowercase server function with `@route`:

```elixir
@route "/api/tasks", method: :post
@auth
@permission "tasks.create"
@rate_limit 30, 60
def create_task(title :: string, priority :: string \\ "medium") do
  clean = validate!(%{"title" => title, "priority" => priority}, %{
    "title" => "required|string|min:2|max:140",
    "priority" => "required|in:low,medium,high"
  })
  db("tasks") |> Query.insert(clean)
  %{"ok" => true}
end
```

## Direct Server RPC (`/_lyn/rpc`)

Any lowercase function in a `.lynx` file can be called directly from client event handlers:

```elixir
<button onClick={fn -> tasks = create_task(draft, "high") end}>Add</button>
```

- Requires `X-Lyn-Rpc: 1` (CSRF protection) and `Content-Type: application/json` (415 otherwise).
- Enforces the exact same `@auth`, `@permission`, `@rate_limit`, and `@middleware` attributes as HTTP endpoints.
- Supports request batching (`{"batch": [...]}` up to 20 calls) and strict argument type coercion.

## Multipart File Uploads

Bind `file :: UploadedFile` in an endpoint parameter; `UploadedFile` validates MIME types, file extensions, size limits, and stores safely via `Lyn.Storage`.

## Validator Rules

Supports `required`, `nullable`, `sometimes`, `string`, `integer`, `numeric`, `boolean`, `array`, `email`, `url`, `ip`, `uuid`, `date`, `json`, `alpha`, `alpha_num`, `alpha_dash`, `min`, `max`, `between`, `size`, `in`, `not_in`, `regex`, `confirmed`, `same`, `different`, `accepted`, `unique:table,col`, and `exists:table,col`. Unknown rules fail closed with `ArgumentError`.
