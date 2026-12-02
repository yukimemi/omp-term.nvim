if vim.g.loaded_omp_term then
  return
end
vim.g.loaded_omp_term = true

if vim.fn.has("nvim-0.11") == 0 then
  vim.notify("omp-term.nvim requires Neovim 0.11 or newer", vim.log.levels.ERROR)
  return
end

local cmd = vim.api.nvim_create_user_command

cmd("Omp", function(opts)
  require("omp_term").open(opts.fargs, opts.bang)
end, { nargs = "*", bang = true, desc = "Open omp (or focus it); ! always starts a new one" })

cmd("OmpToggle", function()
  require("omp_term").toggle()
end, { desc = "Show or hide the omp console" })

cmd("OmpPrompt", function()
  require("omp_term").prompt()
end, { desc = "Open the omp prompt" })

cmd("OmpSend", function(opts)
  local range = opts.range > 0 and { opts.line1, opts.line2 } or nil
  require("omp_term").send(range, opts.args)
end, { range = true, nargs = "*", desc = "Add an @file[:range] reference to the omp prompt" })

cmd("OmpAttach", function()
  require("omp_term").attach()
end, { desc = "Join a running omp session published by `omp collab`" })
