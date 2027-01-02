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

-- vim.wait() hardly polls a condition that calls into the child: it runs to its timeout.
local function eventually(condition)
  local deadline = uv.hrtime() + 15e9
  while not condition() do
    if uv.hrtime() > deadline then
      return false
    end
    uv.sleep(20)
  end
  return true
end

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
        -- The host cannot quit once its directory is gone.
        vim.wait(15000, function()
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
    local reached = eventually(function()
      local lines = child.api.nvim_buf_get_lines(buf, 0, -1, false)
      for i = #lines, 1, -1 do
        local report, mark = lines[i]:match("PTY width: (%d+)(!?)")
        if report then
          latest = tonumber(report)
          return latest == expected and (not probed or mark == "!")
        end
      end
      return false
    end)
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
  assert(eventually(function()
    return child.lua([[vim.cmd("redraw!"); return vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff]]) == 1
  end))
  eq(width, child.api.nvim_win_get_width(0))
  -- Wait until the host has processed the redraw's resize messages before probing the actual PTY.
  child.lua([[return vim.rpcrequest(require("omp_term.console").get(...).rpc, "nvim_eval", "1")]], { buf })
  eq(0, vim.fn.writefile({}, probe))
  expect_width(width - (vim.fn.has("win32") == 1 and 2 or 1), true)

  child.lua([[vim.o.columns = ...; vim.cmd("redraw!")]], { width + 4 })
  expect_width(width + 3)

  -- On Windows the terminal only becomes wider when that is worth a rewrite of omp's transcript.
  child.cmd("setlocal statuscolumn=")
  child.lua([[vim.o.columns = ...; vim.cmd("redraw!")]], { width + 9 })
  expect_width(width + 9)

  local float = child.lua(
    [[
    local buf, width = ...
    vim.wo.statuscolumn = "|||||||||"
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
    { float, width + 6 }
  )
  expect_width(width + 6)
end

-- Reports every size its terminal had, and once more with a mark when `probe` exists.
local size_fixture = [[lua
  local probe = %q
  local tty = assert(vim.uv.new_tty(1, false))
  local last, answered
  io.write("\27[?2004h\27]0;omp title\7before clear\r\n")
  io.flush()
  vim.uv.sleep(300)
  io.write("\27[H\27[2J\27[3Jafter clear\r\n")
  io.flush()
  local timer = assert(vim.uv.new_timer())
  timer:start(0, 20, function()
    local width, height = tty:get_winsize()
    local size = width .. "x" .. height
    local requested = vim.uv.fs_stat(probe) ~= nil
    if size ~= last or requested ~= answered then
      io.write("PTY size: " .. size .. (requested and "!" or "") .. "\r\n")
      io.flush()
      last, answered = size, requested
    end
  end)
]]

local function open_console(probe, persistent)
  local buf = child.lua(
    [[
    local root, state, fixture, persistent = ...
    vim.opt.runtimepath:prepend(root)
    vim.env.XDG_STATE_HOME = state
    require("omp_term").setup({ opener = "enew", checktime = false, persistent = persistent })
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", fixture }
    return assert(require("omp_term.console").open(cmd, root)).buf
  ]],
    { uv.cwd(), state, size_fixture:format(probe), persistent }
  )
  if persistent then
    host = child.lua([[return require("omp_term.console").get(...).host]], { buf })
  end
  return buf
end

local function screen(buf)
  return table.concat(child.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function expect_screen(buf, text)
  local found = eventually(function()
    return screen(buf):find(text, 1, true) ~= nil
  end)
  if not found then
    error(("%q not found in:\n%s"):format(text, screen(buf)))
  end
end

T["the prompt split does not resize the terminal"] = test.new_set({
  parametrize = { { true, "" }, { true, "bar" }, { false, "" }, { false, "bar" } },
})

T["the prompt split does not resize the terminal"]["persistent and winbar"] = function(persistent, winbar)
  if not persistent and vim.fn.has("win32") == 1 then
    test.skip("ConPTY shows no output in a Neovim without a console")
  end
  child.o.winbar = winbar
  local probe = vim.fs.joinpath(state, "probe")
  vim.fn.mkdir(state, "p")
  local buf = open_console(probe, persistent)
  local win = child.api.nvim_get_current_win()
  local height = child.fn.getwininfo(win)[1].height
  local size = ("PTY size: %dx%d"):format(child.api.nvim_win_get_width(win), height)
  expect_screen(buf, size)
  local function sizes()
    local found = {}
    for reported in screen(buf):gmatch("PTY size: %d+x%d+") do
      found[#found + 1] = reported
    end
    return found
  end
  local before = #sizes()

  child.type_keys([[<C-\><C-n>]], "<CR>", "<Esc>")
  child.cmd("redraw!")
  eq(true, child.fn.getwininfo(win)[1].height < height)
  vim.wait(200)
  child.cmd("resize +3 | redraw!")
  vim.wait(200)
  -- The window shows the end of the output, in the very tick that closes the prompt and afterwards.
  local function expect_end()
    local info = child.fn.getwininfo(win)[1]
    eq({ height, child.api.nvim_buf_line_count(buf) - height + 1 }, { info.height, info.topline })
  end
  child.cmd("close | redraw!")
  expect_end()
  vim.wait(200)
  expect_end()
  eq(1, #child.fn.win_findbuf(buf))
  eq(0, vim.fn.writefile({}, probe))
  expect_screen(buf, size .. "!")
  eq(before + 1, #sizes())
end

T["the terminal keeps its width when the console window leaves with the prompt open"] = function()
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  local win = child.api.nvim_get_current_win()
  local size = ("PTY size: %dx%d"):format(child.api.nvim_win_get_width(win), child.fn.getwininfo(win)[1].height)
  expect_screen(buf, size)
  child.type_keys([[<C-\><C-n>]], "<CR>", "<Esc>")
  child.cmd("redraw!")
  -- In one tick, so no scheduled callback runs between the console window leaving and the redraw.
  child.lua(
    [[
    vim.api.nvim_win_set_buf(..., vim.api.nvim_create_buf(true, true))
    vim.cmd("redraw!")
  ]],
    { win }
  )
  vim.wait(200)
  eq(true, screen(buf):find(size, 1, true) ~= nil)
end

T["a rewritten transcript is rendered at once"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  child.lua(
    [[
    local buf = ...
    _G.relay = function(data) require("omp_term.console").relay(buf, data) end
    relay("\27[2J\27[3J\27[Hhalf-written")
  ]],
    { buf }
  )
  -- Each full repaint extends the wait.
  for _ = 1, 3 do
    vim.wait(250)
    child.lua([[relay("\27[H\27[2Jhalf-written")]])
  end
  eq(nil, screen(buf):find("half-written", 1, true))
  child.lua([[relay("\27[H\27[2Jcomplete")]])
  expect_screen(buf, "complete")
  eq(nil, screen(buf):find("half-written", 1, true))
  eq(nil, screen(buf):find("PTY size", 1, true))
  -- Normal output is rendered without delay again.
  eq(vim.NIL, child.lua([[relay("x"); return require("omp_term.console").get(...).held]], { buf }))
end

T["the hidden window follows the gutter and goes away when the split fails"] = function()
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  local win = child.api.nvim_get_current_win()
  local width = child.api.nvim_win_get_width(win)
  local function hidden_width()
    return child.lua(
      [[
      vim.cmd("redraw!")
      local hidden = require("omp_term.console").get(...).height_win
      return hidden and vim.api.nvim_win_is_valid(hidden) and vim.api.nvim_win_get_width(hidden) or 0
    ]],
      { buf }
    )
  end
  expect_screen(buf, "PTY size")
  child.type_keys([[<C-\><C-n>]])
  -- No room for a second window.
  child.o.winheight = child.api.nvim_win_get_height(win)
  child.o.winminheight = child.api.nvim_win_get_height(win)
  eq(false, child.lua_get([[(pcall(require("omp_term").prompt))]]))
  vim.wait(100)
  eq(0, hidden_width())

  child.o.winminheight = 1
  child.o.winheight = 1
  child.type_keys("<CR>", "<Esc>")
  eq(width, hidden_width())
  child.api.nvim_set_option_value("statuscolumn", "|||", { win = win })
  hidden_width()
  vim.wait(100)
  eq(width - 3, hidden_width())
end

T["the prompt opens over a collapsed console window"] = function()
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  child.type_keys([[<C-\><C-n>]])
  child.o.winminheight = 0
  local win = child.api.nvim_get_current_win()
  child.cmd("new | wincmd _")
  eq(0, child.api.nvim_win_get_height(win))
  local open = [[(pcall(require("omp_term.prompt").open, require("omp_term.console").get(...)))]]
  eq(true, child.lua_get(open, { buf }))
end

T["attaching keeps the host's width in a slightly wider window"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY makes omp rewrite its transcript after a resize")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  local width = child.api.nvim_win_get_width(0)
  expect_screen(buf, ("PTY size: %dx"):format(width))
  local function reattach(columns)
    return child.lua(
      [[
      local buf, host, columns = ...
      local console = require("omp_term.console")
      console.detach(console.get(buf))
      vim.o.columns = columns
      local c = assert(console.reattach(host))
      vim.cmd("redraw!")
      vim.wait(100)
      vim.cmd("redraw!")
      return { c.buf, c.size[1] }
    ]],
      { buf, host, columns }
    )
  end
  local attached = reattach(width + 4)
  eq(width, attached[2])
  buf = attached[1]
  eq(width + 5, reattach(width + 5)[2])
end

T["growing line numbers do not resize the terminal"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY makes omp rewrite its transcript after a resize")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  local function grow(column, lines)
    return child.lua(
      [[
      local buf, column, lines = ...
      local c = require("omp_term.console").get(buf)
      local win = vim.api.nvim_get_current_win()
      vim.wo[win].statuscolumn = column
      vim.cmd("redraw!")
      c.feed(("x\r\n"):rep(lines))
      vim.wait(200)
      vim.cmd("redraw!")
      return { c.size[1], vim.fn.getwininfo(win)[1].textoff, vim.api.nvim_buf_line_count(buf) }
    ]],
      { buf, column, lines }
    )
  end
  local width = child.api.nvim_win_get_width(0)
  -- Room for the line numbers of a full scrollback, and a space.
  eq({ width - 6, 3 }, vim.list_slice(grow("%{v:lnum} ", 1), 1, 2))
  for _, lines in ipairs({ 100, 1000, 10000 }) do
    eq(width - 6, grow("%{v:lnum} ", lines)[1])
  end
  eq({ width - 6, 6 }, vim.list_slice(grow("%{v:lnum} ", 1), 1, 2))
  -- A gutter that became narrower does not make the terminal wider.
  eq({ width - 6, 2 }, vim.list_slice(grow("| ", 1), 1, 2))
end

T["showing a console again in the same window does not resize the terminal"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY makes omp rewrite its transcript after a resize")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  local sizes = child.lua(
    [[
    local buf = ...
    local c = require("omp_term.console").get(buf)
    local win = vim.api.nvim_get_current_win()
    vim.wo[win].statuscolumn = "%{v:lnum} "
    vim.cmd("redraw!")
    local sizes, size = 0, c.size
    for _ = 1, 3 do
      vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, true))
      vim.wait(50)
      vim.cmd("redraw!")
      c.feed(("x\r\n"):rep(20))
      vim.api.nvim_win_set_buf(win, buf)
      vim.wait(50)
      vim.cmd("redraw!")
      if c.size ~= size then
        sizes, size = sizes + 1, c.size
      end
    end
    return sizes
  ]],
    { buf }
  )
  eq(0, sizes)
end

T["a long rewrite only shows complete screens"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  local seen = child.lua(
    [[
    local buf = ...
    local console = require("omp_term.console")
    local seen = {}
    local function look()
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      for _, word in ipairs({ "partial", "complete" }) do
        seen[word] = seen[word] or text:find(word, 1, true) ~= nil
      end
    end
    console.relay(buf, "\27[2J\27[3J")
    local start = vim.uv.hrtime()
    while vim.uv.hrtime() - start < 11.5e9 do
      console.relay(buf, "\27[?25l\27[H\27[2Jcomplete\27[?25h")
      console.relay(buf, "\27[?25l\27[H\27[2Jpartial")
      vim.wait(200)
      look()
    end
    return seen
  ]],
    { buf }
  )
  eq({ partial = false, complete = true }, seen)
end

T["a rewrite that pauses is collected again when it goes on"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  local held = child.lua(
    [[
    local buf = ...
    local console = require("omp_term.console")
    local c, held = console.get(buf), {}
    console.relay(buf, "\27[2J\27[3J")
    vim.wait(1500, function() return not c.held end, 20)
    held[1] = c.held ~= nil
    console.relay(buf, "\27[Hhalf-written")
    held[2] = c.held ~= nil
    vim.wait(1500, function() return not c.held end, 20)
    console.relay(buf, "a line\r\n")
    held[3] = c.held ~= nil
    local resume_by = c.paused.resume_by
    console.relay(buf, ("many lines\r\n"):rep(20))
    held[4] = c.held ~= nil
    vim.wait(1500, function() return not c.held end, 20)
    -- Lines alone do not extend the time.
    held[6] = c.paused.resume_by == resume_by
    -- Long after the rewrite, a full repaint is normal output.
    c.paused.resume_by = vim.uv.now()
    console.relay(buf, "\27[Hnormal")
    held[5] = c.held ~= nil
    return held
  ]],
    { buf }
  )
  eq({ false, true, false, true, false, true }, held)
end

T["output after a reattach is not taken for a rewrite that goes on"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  local held = child.lua(
    [[
    local buf, host = ...
    local console = require("omp_term.console")
    console.detach(console.get(buf))
    local c = assert(console.reattach(host))
    -- The replay is collected for a moment in case it ends in the middle of a rewrite.
    vim.wait(2000, function() return not c.held end, 20)
    console.relay(c.buf, "\27[Hupdate" .. ("a line\r\n"):rep(20))
    return c.held ~= nil
  ]],
    { buf, host }
  )
  eq(false, held)
end

T["a scrollback clear split across two reads still starts a rewrite"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  local rewriting = child.lua(
    [[
    local buf = ...
    local console = require("omp_term.console")
    console.relay(buf, "\27[2J\27")
    console.relay(buf, "[")
    console.relay(buf, "3J\27[Hhalf-written")
    local held = console.get(buf).held
    return held and held.rewriting
  ]],
    { buf }
  )
  eq(true, rewriting)
end

T["a rewrite without a complete screen is rendered after the limit"] = function()
  if vim.fn.has("win32") == 0 then
    test.skip("only ConPTY splits a rewrite into partial screens")
  end
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  vim.wait(1500)
  local shown = child.lua(
    [[
    local buf = ...
    local console = require("omp_term.console")
    console.relay(buf, "\27[2J\27[3J")
    local start = vim.uv.hrtime()
    while vim.uv.hrtime() - start < 12e9 do
      console.relay(buf, "\27[?25l\27[H\27[2Jhidden")
      vim.wait(200)
      if table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("hidden", 1, true) then
        return (vim.uv.hrtime() - start) / 1e6
      end
    end
  ]],
    { buf }
  )
  eq(true, shown ~= vim.NIL and shown < 11500)
end

T["the host asks for a repaint only if the trimmed log leaves older rows on the screen"] = test.new_set({
  parametrize = {
    { "lines", false },
    { "updates", true },
    { "alternate", true },
    { "alternate 1047", true },
    { "margins", true },
    { "dropped margins", true },
    { "reset margins", false },
  },
})

T["the host asks for a repaint only if the trimmed log leaves older rows on the screen"]["output"] = function(
  kind,
  repaint
)
  if vim.fn.has("win32") == 1 then
    test.skip("ConPTY does not pass enough output through to fill the log")
  end
  vim.fn.mkdir(state, "p")
  local done = vim.fs.joinpath(state, "done")
  local fixture = [[lua
    -- The text starts with "c", which must not pass for a terminal reset where the trimmed log starts with it.
    local kind, text = %q, "c" .. ("x"):rep(69)
    local alternate = kind == "alternate" and "1049" or kind == "alternate 1047" and "1047"
    if alternate then io.write("\27[?" .. alternate .. "h") end
    if kind ~= "lines" and not alternate then io.write("\27[1;1Hheader") end
    if kind == "dropped margins" or kind == "reset margins" then io.write("\27[2;24r") end
    for i = 1, 70000 do
      local update = kind == "updates" or kind == "margins"
      io.write(update and ("\27[5;1H" .. text) or (text .. "\r\n"))
    end
    if kind == "margins" then io.write("\27[2;24r\27[24;1H" .. ("\r\n"):rep(48)) end
    if kind == "reset margins" then io.write("\27[r\27[24;1H" .. ("\r\n"):rep(48)) end
    if alternate then io.write("\27[?" .. alternate .. "l") end
    io.flush()
    vim.fn.writefile({}, %q)
  ]]
  child.lua(
    [[
    local root, state = ...
    vim.opt.runtimepath:prepend(root)
    vim.env.XDG_STATE_HOME = state
  ]],
    { uv.cwd(), state }
  )
  host = child.lua(
    [[
    local root, fixture = ...
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-c", fixture }
    return assert(require("omp_term.host").spawn(cmd, root, nil, nil, { 80, 24 }))
  ]],
    { uv.cwd(), fixture:format(kind, done) }
  )
  assert(eventually(function()
    return uv.fs_stat(done) ~= nil
  end))
  vim.wait(500)
  local asked = child.lua(
    [[
    local rpc = assert(require("omp_term.host").connect(...))
    local chan = vim.rpcrequest(rpc, "nvim_get_api_info")[1]
    local state = vim.rpcrequest(rpc, "nvim_exec_lua", "return _G.omp_term_attach(...)", { chan, 0 })
    vim.fn.chanclose(rpc)
    return state.repaint == true
  ]],
    { host }
  )
  eq(repaint, asked)
end

T["the host drops output from before a full clear but keeps its modes"] = function()
  vim.fn.mkdir(state, "p")
  local buf = open_console(vim.fs.joinpath(state, "probe"), true)
  expect_screen(buf, "PTY size")
  child.lua(
    [[
    local console = require("omp_term.console")
    console.detach(console.get(...))
  ]],
    { buf }
  )
  local replay = child.lua(
    [[
    local rpc = assert(require("omp_term.host").connect(...))
    local chan = vim.rpcrequest(rpc, "nvim_get_api_info")[1]
    local state
    vim.wait(2000, function()
      state = vim.rpcrequest(rpc, "nvim_exec_lua", "return _G.omp_term_attach(...)", { chan, 0 })
      return state.segments ~= nil
    end, 20)
    vim.fn.chanclose(rpc)
    return vim.iter(state.segments):map(function(seg) return seg[3] end):join("")
  ]],
    { host }
  )
  eq(nil, replay:find("before clear", 1, true))
  eq(true, replay:find("after clear", 1, true) ~= nil)
  eq(true, replay:find("\27[?2004h", 1, true) ~= nil)
  eq(true, replay:find("\27]2;omp title\27\\", 1, true) ~= nil)
end

return T
