# Editors

The folder `editors/` of the repository has settings for Neovim, Helix, Zed and VS Code. The first two can use Lyn's language server; all four can color `.lynx` files.

| | Colors | Errors while you type, completion, go to definition |
| --- | --- | --- |
| Neovim | As Elixir, with one line | Yes |
| Helix | As Elixir, with one line | Yes |
| Zed | As Elixir | No |
| VS Code | Lyn's own grammar and snippets, from a small local extension | No |

## The language server

`lynx lsp` speaks the Language Server Protocol over standard input and output. An editor starts it; you don't.

| It does | |
| --- | --- |
| Diagnostics | Mistakes in markup and syntax, as `lynx check` finds them, while you type |
| Completion | `state`, `context`, `live`, `call`, `Page.*`, the attributes such as `@auth`, and the components and functions of the open file |
| Hover | One line about Lyn's own functions |
| Go to definition | Functions and components in the same file |
| Outline | The functions and components of the file |

It knows one file at a time, and nothing about Elixir's own modules.

> Start it with `LC_ALL=C` in its environment, as below. With a UTF-8 locale it stops at the first character such as `€`, and answers to a hover are garbled.

## Neovim

Put this in your `init.lua`. It needs Neovim 0.10 or newer, and `lynx` on your `PATH`:

```lua
vim.filetype.add({ extension = { lynx = "lynx" } })
vim.treesitter.language.register("elixir", "lynx")

vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynx",
  callback = function(ev)
    pcall(vim.treesitter.start, ev.buf, "elixir")
    vim.bo[ev.buf].commentstring = "# %s"
    vim.lsp.start({
      name = "lyn-elixir-lsp",
      cmd = { "lynx", "lsp" },
      cmd_env = { LC_ALL = "C" },
      root_dir = vim.fs.root(ev.buf, { "lyn.json", "mix.exs", ".git" }),
    })
  end,
})
```

The colors come from the Elixir parser of Tree-sitter, if you have it installed (`:TSInstall elixir`).

## Helix

In `~/.config/helix/languages.toml`:

```toml
[[language]]
name = "lynx"
scope = "source.lynx"
grammar = "elixir"
file-types = ["lynx"]
comment-token = "#"
indent = { tab-width = 2, unit = "  " }
language-servers = ["lyn-elixir-lsp"]

[language-server.lyn-elixir-lsp]
command = "lynx"
args = ["lsp"]
environment = { LC_ALL = "C" }
```

For colors, copy Elixir's queries: `mkdir -p ~/.config/helix/runtime/queries/lynx`, and put a `highlights.scm` there with the line `; inherits: elixir`. `hx --health lynx` shows whether
Helix finds the server.

## Zed

Open Zed's settings and treat the files as Elixir:

```json
{
  "file_types": { "Elixir": ["lynx"] }
}
```

Elixir's own language server then looks at them too and reports the markup as mistakes. Turn it off for such projects.

## VS Code

`editors/vscode/` has a grammar and snippets, but not the file that makes them an extension. Copy the folder to `~/.vscode/extensions/lyn-elixir/` and add this `package.json` to it:

```json
{
  "name": "lyn-elixir",
  "displayName": "Lyn Elixir",
  "publisher": "local",
  "version": "0.0.1",
  "engines": { "vscode": "^1.80.0" },
  "contributes": {
    "languages": [{ "id": "lynx", "extensions": [".lynx"], "aliases": ["Lyn Elixir"] }],
    "grammars": [{ "language": "lynx", "scopeName": "source.lynx", "path": "./syntaxes/lynx.tmLanguage.json" }],
    "snippets": [{ "language": "lynx", "path": "./snippets/lynx.json" }]
  }
}
```

Restart VS Code. Typing `lyncomp` offers a component, and `lynadmin` an endpoint for the admin console.

## Checks outside the editor

`lynx check --format=github` prints mistakes so that GitHub shows them at their lines in a pull request. See [CLI](cli.md#check).

## Another editor

Any editor with a language client works. It starts `lynx lsp` with `LC_ALL=C`, for files that end in `.lynx`, in the folder that has `lyn.json`.
