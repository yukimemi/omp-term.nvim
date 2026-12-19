local test = require("mini.test")
local eq = test.expect.equality
local child = test.new_child_neovim()
local state, host

local T = test.new_set({
  hooks = {
    pre_case = function()
      state = vim.fn.has("win32") == 1 and vim.fn.tempname() or assert(vim.uv.fs_mkdtemp("/tmp/omp-XXXXXX"))
      vim.fn.mkdir(state, "p")
      child.start()
    end,
    post_case = function()
      if host then
        vim.uv.kill(host.omp_pid, "sigterm")
        vim.wait(2000, function()
          local _, _, err = vim.uv.kill(host.pid, 0)
          return err == "ESRCH"
        end, 20)
      end
      child.stop()
      vim.fn.delete(state, "rf")
    end,
  },
})

T["Enter reopens a usable prompt after :bd!"] = function()
  local result = vim.fs.joinpath(state, "received")
  host = child.lua(
    [[
    local root, state = ...
    vim.opt.runtimepath:prepend(root)
    vim.env.XDG_STATE_HOME = state
    local cmd = vim.fn.has("win32") == 1 and { "cmd.exe", "/d", "/q" } or { "sh", "-i" }
    require("omp_term").setup({ opener = "enew", checktime = false, bracketed_paste = false, persistent = true })
    return assert(require("omp_term.console").open(cmd, state)).host
  ]],
    { vim.uv.cwd(), state }
  )
  local console = child.api.nvim_get_current_win()
  local buf = child.api.nvim_get_current_buf()
  local function expect_received(text)
    local received = vim.wait(2500, function()
      local ok, lines = pcall(vim.fn.readfile, result)
      return ok and lines[1] == text
    end, 20)
    if not received then
      local screen = table.concat(child.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      error(("terminal did not receive %q:\n%s"):format(text, screen))
    end
  end

  child.type_keys([[<C-\><C-n>]], "<CR>", "echo ready>received", "<C-s>")
  expect_received("ready")
  child.type_keys("discard me", "<Esc>", "q", "<CR>")
  eq({ "discard me" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
  child.type_keys("<Esc>", ":bd!<CR>")
  child.api.nvim_set_current_win(console)
  child.type_keys("<CR>")
  eq({ "" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
  child.type_keys("echo reopened>received", "<Esc>", "<CR>")
  expect_received("reopened")
end

return T
