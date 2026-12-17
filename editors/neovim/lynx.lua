-- Neovim filetype + LSP 3.17 configuration for Lyn Elixir (.lynx)
vim.filetype.add({ extension = { lynx = "lynx" } })

vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynx",
  callback = function(ev)
    vim.lsp.start({
      name = "lyn-elixir-lsp",
      cmd = { "lynx", "lsp" },
      root_dir = vim.fs.root(ev.buf, { "lyn.json", "mix.exs", ".git" }),
    })
  end,
})
