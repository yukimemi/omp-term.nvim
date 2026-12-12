vim.opt.runtimepath:prepend(vim.uv.cwd())
vim.opt.runtimepath:prepend("deps/mini.nvim")

local test = require("mini.test")
local file = assert(arg[1], "expected a test file")
test.setup({
  collect = {
    find_files = function()
      return { file }
    end,
  },
  execute = { reporter = test.gen_reporter.stdout({ quit_on_finish = true }) },
})
test.run()
