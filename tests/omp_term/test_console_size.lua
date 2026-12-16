local uv = vim.uv
local test = require("mini.test")
local eq = test.expect.equality
local child = test.new_child_neovim()

local fixture = [[lua
  local probe = %q
  local tty = assert(vim.uv.new_tty(1, false))
  local last, answered
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 20, function()
    local width = assert(tty:get_winsize())
    local requested = vim.uv.fs_stat(probe) ~= nil
    if width ~= last or requested ~= answered then
      io.write("\r\27[2KPTY width: " .. width .. (requested and "!" or "") .. "\n")
      io.flush()
      last, answered = width, requested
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

T["persistent PTY fits the gutter without widening on a ConPTY repaint"] = function()
  local width = child.api.nvim_win_get_width(0)
  local probe = vim.fs.joinpath(state, "probe")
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
    { uv.cwd(), state, fixture:format(probe) }
  )
  local buf = child.lua([[return assert(require("omp_term.console").reattach(...)).buf]], { host })

  local function expect_width(expected, probed)
    local latest
    local reached = vim.wait(2500, function()
      local lines = child.api.nvim_buf_get_lines(buf, 0, -1, false)
      for i = #lines, 1, -1 do
        local report, mark = lines[i]:match("PTY width: (%d+)(!?)")
        if report then
          latest = tonumber(report)
          return latest == expected and (not probed or mark == "!")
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

  -- Change the number of terminal lines so Neovim can contract the evaluated gutter.
  child.lua(
    [[
    local c = require("omp_term.console").get(...)
    vim.g.omp_term_test_gutter = "|"
    c.feed(("\r\n"):rep(vim.api.nvim_win_get_height(0) + 3))
  ]],
    { buf }
  )
  assert(vim.wait(2500, function()
    return child.lua([[vim.cmd("redraw!"); return vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff]]) == 1
  end, 20))
  eq(width, child.api.nvim_win_get_width(0))
  -- Wait until the host has processed the redraw's resize messages before probing the actual PTY.
  child.lua([[return vim.rpcrequest(require("omp_term.console").get(...).rpc, "nvim_eval", "1")]], { buf })
  eq(0, vim.fn.writefile({}, probe))
  expect_width(width - (vim.fn.has("win32") == 1 and 2 or 1), true)

  child.lua([[vim.o.columns = ...; vim.cmd("redraw!")]], { width + 4 })
  expect_width(width + 3)

  child.cmd("setlocal statuscolumn=")
  child.cmd("redraw!")
  expect_width(width + 4)

  local float = child.lua(
    [[
    local buf, width = ...
    vim.wo.statuscolumn = "||||"
    local win = vim.api.nvim_open_win(buf, false, {
      relative = "editor", row = 0, col = 0, width = width - 1, height = 4, style = "minimal",
    })
    vim.wo[win].statuscolumn = ""
    vim.cmd("redraw!")
    return win
  ]],
    { buf, width }
  )
  expect_width(width)

  -- The float gains the widest text area even though it remains the narrower window.
  child.lua(
    [[
    local win, width = ...
    vim.api.nvim_win_set_config(win, { width = width })
    vim.cmd("redraw!")
  ]],
    { float, width + 3 }
  )
  expect_width(width + 3)
end

return T
