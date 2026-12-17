# Getting Started with Lyn Elixir (`.lynx`)

**Lyn Elixir** is a zero-dependency full-stack Elixir + JSX framework running on the BEAM. Write components, pages, REST endpoints, and RPC functions in `.lynx` files with automatic SSR, reactive browser islands, native SQLite 3, Studio (`/_lyn/studio`), and an Application Admin Console (`/_lyn/admin`).

## Requirements

- Elixir 1.18+ / Erlang/OTP 27+
- System C compiler (`cc`) + `libsqlite3` (auto-compiled by `mix compile` into `priv/lyn_sqlite_port`)
- Zero Hex runtime dependencies (`deps: []`)

## Quick Start

```bash
# Scaffold a new project (presets: default, minimal, api, saas)
./bin/lynx new my_app --preset=default

# Run static compilation checks
./bin/lynx check my_app

# Start the concurrent BEAM dev server with HMR, Studio, and Admin Console
./bin/lynx serve my_app --port=8080
```

## Single-File Starter

```elixir
# app.lynx
def greet(name :: string) do
  "Hello, #{String.upcase(name)} from BEAM!"
end

def App() do
  Page.title("Lyn Elixir")
  count = state(0)
  msg = state("")

  <main>
    <h1>Count: {count}</h1>
    <button onClick={fn -> count = count + 1 end}>+</button>
    <button onClick={fn -> msg = greet("Ada") end}>Call Server</button>
    <p>{msg}</p>
  </main>
end
```

Run directly:

```bash
./bin/lynx serve examples/app.lynx
```
