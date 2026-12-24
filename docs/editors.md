# Editors

Plugins for every editor, VS Code included, are in [lynjsx/lyn-editors](https://github.com/lynjsx/lyn-editors). The settings below need none of them: Neovim and Helix can use Lyn's language server, and all four can color `.lynx` files.

| | Colors | Errors while you type, completion, go to definition |
| --- | --- | --- |
| Neovim | As Elixir, with one line | Yes |
| Helix | As Elixir, with one line | Yes |
| Zed | As Elixir | No |
| VS Code | Lyn's own grammar and snippets, from the Lyn extension | Yes |

## The language server

`lynx lsp` speaks the Language Server Protocol over standard input and output. An editor starts it; you don't.

| It does | |
| --- | --- |
| Diagnostics | Mistakes in markup and syntax while you type; then the Elixir compiler's errors and warnings, as `lynx check` finds them |
| Completion | `state`, `context`, `live`, `call`, `Page.*`, the attributes such as `@auth`, and the components and functions of the open file |
| Hover | One line about Lyn's own functions |
| Go to definition | Functions and components in the same file |
| Outline | The functions and components of the file |

When Lyn's compiler has nothing against the file, the server compiles the code the file becomes with the Elixir compiler
(the text in the editor, saved or not, with the other files of the app loaded), in the background and shortly after you
stop typing. Variables and functions that don't exist and the compiler's other errors show at their lines, as errors;
its warnings, such as an unused variable or a call of a function another module doesn't have, as warnings. As in
`lynx check`, the modules of the app's own `.ex` files aren't loaded, so calls of them aren't checked. Completion,
hover and go to definition know one file at a time.

## Neovim

Put this in your `init.lua`. It needs Neovim 0.10 or newer, and `lynx` on your `PATH`:

```lua
vim.filetype.add({ extension = { lynx = "lynx", lex = "lynx" } })
vim.treesitter.language.register("elixir", "lynx")

vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynx",
  callback = function(ev)
    pcall(vim.treesitter.start, ev.buf, "elixir")
    vim.bo[ev.buf].commentstring = "# %s"
    vim.lsp.start({
      name = "lyn-elixir-lsp",
      cmd = { "lynx", "lsp" },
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
file-types = ["lynx", "lex"]
comment-token = "#"
indent = { tab-width = 2, unit = "  " }
language-servers = ["lyn-elixir-lsp"]

[language-server.lyn-elixir-lsp]
command = "lynx"
args = ["lsp"]
```

For colors, copy Elixir's queries: `mkdir -p ~/.config/helix/runtime/queries/lynx`, and put a `highlights.scm` there with the line `; inherits: elixir`. `hx --health lynx` shows whether
Helix finds the server.

## Zed

Open Zed's settings and treat the files as Elixir:

```json
{
  "file_types": { "Elixir": ["lynx", "lex"] }
}
```

Elixir's own language server then looks at them too and reports the markup as mistakes. Turn it off for such projects.

## VS Code

The Lyn extension colours `.lynx`, suggests names, jumps to definitions and shows this language server's errors. It covers
every Lyn language and works in VS Code, Cursor, Windsurf and VSCodium. Download the `.vsix` of its latest `vscode-v…` release
from [lynjsx/lyn-editors](https://github.com/lynjsx/lyn-editors/releases?q=vscode-v&expanded=true) and run "Extensions:
Install from VSIX". Plugins for the other editors are in the same repository.

## Checks outside the editor

`lynx check --format=github` prints mistakes so that GitHub shows them at their lines in a pull request. See [CLI](cli.md#check).

## Another editor

Any editor with a language client works. It starts `lynx lsp` for files that end in `.lynx` or `.lex`, in the folder that has `lyn.json`.
