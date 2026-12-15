local uv = vim.uv
local test = require("mini.test")
local eq = test.expect.equality
local child = test.new_child_neovim()

local fixture = [[lua
  local tty = assert(vim.uv.new_tty(1, false))
  local last
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 20, function()
    local width = assert(tty:get_winsize())
    if width ~= last then
      io.write("\r\27[2KPTY width: " .. width .. "\n")
      io.flush()
      last = width
    end
  end)
]]

local state, host
local T = test.new_set({
  hooks = {
    pre_case = function()
      -- host.lua puts its Unix socket under XDG_STATE_HOME; macOS's long $TMPDIR would push
      -- that path past the 104-byte sun_path limit, so use a short directory under /tmp.
      state = vim.fn.has("win32") == 1 and vim.fn.tempname() or assert(uv.fs_mkdtemp("/tmp/omp-XXXXXX"))
      host = nil
      child.start()
    end,
    post_case = function()
      if host then
        uv.kill(host.omp_pid, "sigterm")
        vim.wait(2000, function()
          local _, _, err = uv.kill(host.pid, 0)
          return err == "ESRCH"
        end, 20)
      end
      child.stop()
      vim.fn.delete(state, "rf")
    end,
  },
})

T["persistent PTY follows gutter width even when the window does not resize"] = function()
  local width = child.api.nvim_win_get_width(0)
  host = child.lua(
    [[
    local root, state, fixture = ...
    vim.opt.runtimepath:prepend(root)
    vim.env.XDG_STATE_HOME = state
    require("omp_term").setup({ opener = "enew", checktime = false })
    local api = vim.api
    local size = { api.nvim_win_get_width(0), api.nvim_win_get_height(0) }
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", fixture }
    return assert(require("omp_term.host").spawn(cmd, root, nil, nil, size))
  ]],
    { uv.cwd(), state, fixture }
  )
  local buf = child.lua([[return assert(require("omp_term.console").reattach(...)).buf]], { host })

  local function expect_width(expected)
    local latest
    local reached = vim.wait(2500, function()
      local lines = child.api.nvim_buf_get_lines(buf, 0, -1, false)
      for i = #lines, 1, -1 do
        local report = lines[i]:match("PTY width: (%d+)")
        if report then
          latest = tonumber(report)
          return latest == expected
        end
      end
      return false
    end, 20)
    if not reached then
      local screen = table.concat(child.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      error(("expected PTY width %d, got %s:\n%s"):format(expected, tostring(latest), screen))
    end
  end

  expect_width(width)
  child.lua([[
    vim.g.omp_term_test_gutter = "|"
    vim.wo.statuscolumn = "%{g:omp_term_test_gutter}"
    vim.cmd("redraw!")
  ]])
  expect_width(width - 1)

  child.lua([[
    vim.g.omp_term_test_gutter = "||"
    vim.cmd("redraw!")
  ]])
  eq(width, child.api.nvim_win_get_width(0))
  expect_width(width - 2)

  child.cmd("setlocal statuscolumn=")
  child.cmd("redraw!")
  expect_width(width)
end

return T
