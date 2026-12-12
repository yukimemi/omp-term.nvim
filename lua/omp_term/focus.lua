local M = { focused = true }

-- Remember focus before the sidebar is loaded without loading any of its dependencies.
vim.api.nvim_create_autocmd({ "FocusLost", "FocusGained" }, {
  group = vim.api.nvim_create_augroup("omp_term_focus", { clear = true }),
  callback = function(ev)
    M.focused = ev.event == "FocusGained"
  end,
})

return M
