# CLI Reference (`./bin/lynx`)

| Command | Description |
|---|---|
| `lynx new <dir> [--preset=default\|minimal\|api\|saas]` | Scaffold a new Lyn Elixir project |
| `lynx serve [dir\|file.lynx] [--host=127.0.0.1] [--port=8080] [--no-hot] [--split] [--replicas=N]` | Start concurrent BEAM HTTP + SSE dev server |
| `lynx check [dir\|file.lynx] [--format=text\|json]` | Static compile check all `.lynx` files |
| `lynx list [dir]` | List pages, endpoints, components, and server functions |
| `lynx compile <file.lynx>` | Print compiled Elixir module for a `.lynx` file |
| `lynx build [dir] [--out=dist]` | Pre-compile project and bundle runtime assets |
| `lynx make <Name> [--page] [dir]` | Generate a component or page `.lynx` file |
| `lynx make:model <Name> [dir]` | Generate an ActiveRecord model in `app/models/` |
| `lynx make:migration <name> [dir]` | Generate a timestamped migration in `migrations/` |
| `lynx make:crud <Model> [dir]` | Generate full CRUD page + endpoints for a model |
| `lynx ui:list` / `ui:add <Name>` / `ui:export` / `ui:install` | Manage built-in & shareable UI Kit components |
| `lynx migrate` / `migrate:rollback` / `migrate:status` | Manage SQL & Elixir database migrations |
| `lynx queue:work` / `queue:status` / `queue:failed` / `queue:retry` | Manage background job queue |
| `lynx schedule:list` / `schedule:run` / `schedule:work` | Inspect and execute scheduled cron tasks |
| `lynx split:plan [dir]` | Inspect `@service` topology for microservice split |
| `lynx service:keygen` | Generate Ed25519 keypair for inter-service auth |
| `lynx lsp` | Start LSP 3.17 language server over stdio |
