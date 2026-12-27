vim.lsp.config("starpls", {
  -- The bundled config targets Bazel: filetype "bzl" and Bazel workspace roots.
  filetypes = { "starlark" },
  root_markers = { ".git" },
  -- starpls reports ytt's `end` keyword and `@ytt:` modules as errors.
  handlers = { ["textDocument/publishDiagnostics"] = function() end },
})
vim.lsp.enable("starpls")
