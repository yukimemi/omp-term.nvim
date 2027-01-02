local test = require("mini.test")
local eq = test.expect.equality
local api, uv = vim.api, vim.uv
local omp = require("omp_term")
local console = require("omp_term.console")
local attach = require("omp_term.attach")
local join, open, reattach = attach.join, console.open, console.reattach
local original_config = vim.deepcopy(omp.config)
local notify, jobstart, system = vim.notify, vim.fn.jobstart, vim.system
local terminal_cmd = { vim.v.progpath, "--headless", "-u", "NONE" }
local terminal_job, note_writer
local agent_dir, state_home, input = vim.env.PI_CODING_AGENT_DIR, vim.env.XDG_STATE_HOME, vim.ui.input
local host = require("omp_term.host")
local persistent_host, persistent_state
local mock_uv, queued, hosts, ancestry
local clock, timers, slices, collab, leases, attempts, fail_spawn, root
local ok = { code = 0, stdout = '{"hosts":[]}' }
local lease_ok = { code = 0, stdout = '{"held":[],"unknown":[]}' }

local function flush()
  -- Reconciliation, scan slices and process completions can each enqueue another callback.
  local done = false
  vim.schedule(function()
    done = true
  end)
  assert(vim.wait(1000, function()
    return done and queued == 0
  end, 1))
end

local function advance(ms)
  local target = clock + ms
  while true do
    local next_job
    for _, jobs in ipairs({ timers, slices }) do
      for _, job in ipairs(jobs) do
        if job.due and job.due <= target and (not next_job or job.due < next_job.due) then
          next_job = job
        end
      end
    end
    if not next_job then
      break
    end
    clock = next_job.due
    next_job.due = nil
    next_job.callback()
    flush()
  end
  clock = target
end

local function focus(focused)
  api.nvim_exec_autocmds(focused and "FocusGained" or "FocusLost", {})
  flush()
end

local function finish(requests, result)
  assert(table.remove(requests, 1), "expected an in-flight request")(result)
  flush()
end

local function sidebar_text()
  return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

local function select_row(pattern)
  assert(vim.fn.search(pattern, "cw") > 0)
  vim.cmd("normal! zv")
end

local function transcript(id, title, body)
  local header = vim.json.encode({ id = id, cwd = root, type = "session", title = title })
  vim.fn.writefile(
    { header, unpack(body or { '{"type":"message"}' }) },
    vim.fs.joinpath(root, "date_" .. id .. ".jsonl")
  )
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      clock, attempts, fail_spawn = 0, 0, false
      timers, slices, collab, leases, ancestry, hosts = {}, {}, {}, {}, {}, {}
      queued = 0
      root = vim.fn.tempname()
      vim.fn.mkdir(root, "p")
      vim.env.XDG_STATE_HOME = vim.fs.joinpath(root, "state")
      omp.config = vim.deepcopy(original_config)
      omp.setup({ exe = "test-omp.cmd", sessions_dir = root })
      -- Keep the fake timers out of Neovim's event loop and the test runner.
      mock_uv = setmetatable({}, { __index = uv })
      local mock_vim = setmetatable({ uv = mock_uv }, { __index = vim })
      local env = setmetatable({ vim = mock_vim }, { __index = _G })
      mock_vim.schedule = function(callback)
        queued = queued + 1
        vim.schedule(function()
          queued = queued - 1
          callback()
        end)
      end
      for _, op in ipairs({ "fs_scandir", "fs_stat", "fs_open", "fs_read", "fs_close" }) do
        mock_uv[op] = function(...)
          local args = { ... }
          if type(args[#args]) ~= "function" then
            return uv[op](...)
          end
          local callback = table.remove(args)
          local value, err = uv[op](unpack(args))
          callback(err, value)
          return true
        end
      end
      for _, module in ipairs({ "sidebar", "sessions" }) do
        package.preload["omp_term." .. module] = function()
          return setfenv(assert(loadfile("lua/omp_term/" .. module .. ".lua")), env)()
        end
      end
      mock_uv.hrtime = function()
        return clock * 1e6
      end
      mock_uv.new_timer = function()
        local timer = {
          start = function(self, delay, repeat_ms, callback)
            eq(repeat_ms, 0)
            self.due, self.callback = clock + delay, callback
          end,
          stop = function(self)
            self.due = nil
          end,
        }
        timers[#timers + 1] = timer
        return timer
      end
      mock_vim.defer_fn = function(callback, delay)
        slices[#slices + 1] = { due = clock + delay, callback = callback }
      end
      mock_vim.system = function(argv, opts, callback)
        if argv[2] == "collab" then
          eq({ argv[3], argv[4], opts.timeout }, { "list", "--json", 5000 })
          attempts = attempts + 1
          if fail_spawn then
            error("controlled spawn failure")
          end
          eq(#collab, 0)
          collab[1] = callback
        elseif argv[2] == "session" and argv[3] == "lease" then
          leases[#leases + 1] = callback
        elseif argv[2] == "--headless" and vim.fs.basename(argv[#argv]) == "ancestry_worker.lua" then
          eq(#ancestry, 0)
          ancestry[1] = callback
        else
          error("unexpected subprocess: " .. vim.inspect(argv))
        end
      end
      package.loaded["omp_term.host"] = {
        connect = host.connect,
        list = function()
          return hosts
        end,
      }
      vim.g.loaded_omp_term = nil
      vim.cmd("runtime plugin/omp_term.lua")
    end,
    post_case = function()
      vim.fn.jobstart, vim.system = jobstart, system
      if persistent_host then
        local c = console.current()
        if c then
          console.detach(c)
        end
        uv.kill(persistent_host.omp_pid, "sigterm")
        vim.wait(2000, function()
          local _, _, err = uv.kill(persistent_host.pid, 0)
          return err == "ESRCH"
        end, 20)
        persistent_host = nil
      end
      if persistent_state then
        vim.fn.delete(persistent_state, "rf")
        persistent_state = nil
      end
      if note_writer then
        note_writer:kill(9)
        note_writer:wait()
        note_writer = nil
      end
      if terminal_job then
        vim.fn.jobstop(terminal_job)
        vim.fn.jobwait({ terminal_job }, 1000)
        terminal_job = nil
        assert(vim.wait(1000, function()
          return #console.list() == 0
        end))
      end
      vim.cmd("silent! tabonly! | silent! only! | enew!")
      flush()
      for _, module in ipairs({ "sidebar", "sessions" }) do
        local name = "omp_term." .. module
        package.loaded[name], package.preload[name] = nil, nil
      end
      package.loaded["omp_term.focus"] = nil
      package.loaded["omp_term.notes"] = nil
      package.loaded["omp_term.host"] = host
      vim.notify, vim.ui.input = notify, input
      attach.join, console.open, console.reattach = join, open, reattach
      vim.env.PI_CODING_AGENT_DIR = agent_dir
      vim.env.XDG_STATE_HOME = state_home
      vim.fn.delete(root, "rf")
    end,
  },
})

T["defaults to ten seconds and warns on invalid intervals"] = function()
  eq(omp.config.sessions_poll_interval, 10000)
  local warnings = {}
  vim.notify = function(message, level)
    eq(level, vim.log.levels.WARN)
    warnings[#warnings + 1] = message
  end
  for _, invalid in ipairs({ 0, -100, 0.5, "2000", false, math.huge, 0 / 0 }) do
    omp.setup({ sessions_poll_interval = 123 })
    eq(omp.config.sessions_poll_interval, 123)
    omp.setup({ sessions_poll_interval = invalid })
    eq(omp.config.sessions_poll_interval, 10000)
  end
  eq(#warnings, 7)
  vim.cmd.OmpSessions()
  finish(collab, ok)
  advance(9999)
  eq(attempts, 1)
  advance(1)
  eq(attempts, 2)
  finish(collab, { code = 1 })
  transcript("new", "History during Collab backoff")
  advance(10000)
  eq({ attempts, #leases }, { 2, 1 })
  finish(leases, lease_ok)
  eq(sidebar_text():find("History during Collab backoff", 1, true) ~= nil, true)
end

T["counts from completion and backs off up to eight times before recovering"] = function()
  omp.setup({ sessions_poll_interval = 500 })
  vim.cmd.OmpSessions()
  advance(2000)
  eq(attempts, 1)
  finish(collab, ok)

  local function expect_after(delay)
    local previous = attempts
    advance(delay - 1)
    eq(attempts, previous)
    advance(1)
    eq(attempts, previous + 1)
  end

  expect_after(1000)
  finish(collab, { code = 1, stdout = ok.stdout })
  expect_after(2000)
  finish(collab, { code = 124, stdout = ok.stdout })
  expect_after(4000)
  finish(collab, { code = 0, stdout = '{"hosts":{}}' })
  fail_spawn = true
  expect_after(4000)
  fail_spawn = false
  expect_after(4000)
  advance(499)
  finish(collab, {
    code = 0,
    stdout = '{"hosts":[{"cwd":"project","sessionName":"Invalid host"},{"instanceId":"one","cwd":"project","sessionName":"Valid host"}]}',
  })
  eq(sidebar_text():find("Valid host", 1, true) ~= nil, true)
  eq(sidebar_text():find("Invalid host", 1, true), nil)
  expect_after(500)
end

T["pauses outside the current tab and while unfocused, coalescing history changes"] = function()
  focus(false)
  eq(package.loaded["omp_term.sidebar"], nil)
  eq(package.loaded["omp_term.sessions"], nil)
  transcript("first", "First history")
  vim.cmd.OmpSessions()
  flush()
  eq({ attempts, #leases }, { 0, 0 })
  focus(true)
  eq({ attempts, #leases }, { 1, 1 })
  finish(collab, ok)
  finish(leases, lease_ok)
  eq(sidebar_text():find("First history", 1, true) ~= nil, true)

  vim.cmd.tabnew()
  flush()
  local changed = require("omp_term.sidebar").changed
  changed()
  changed()
  advance(12000)
  eq({ attempts, #leases }, { 1, 0 })
  vim.cmd.tabprevious()
  flush()
  eq({ attempts, #leases }, { 2, 1 })
  finish(collab, ok)
  finish(leases, lease_ok)
  focus(false)
  changed()
  advance(12000)
  eq({ attempts, #leases }, { 2, 0 })
  focus(true)
  eq({ attempts, #leases }, { 3, 1 })
  finish(collab, ok)
  finish(leases, lease_ok)
  focus(false)
  focus(true)
  eq({ attempts, #leases, #timers }, { 3, 0, 1 })
end

T["discards queued timers on close and shares an in-flight poll when reopened"] = function()
  omp.setup({ sessions_poll_interval = 500 })
  vim.cmd.OmpSessions()
  flush()
  local stale = timers[1].callback
  stale() -- Queue its main-loop callback just before closing the sidebar.
  vim.cmd.OmpSessions()
  finish(collab, ok)
  advance(1000)
  eq({ attempts, timers[1].due }, { 1, nil })

  vim.cmd.OmpSessions()
  flush()
  eq(attempts, 2)
  vim.cmd.OmpSessions()
  vim.cmd.OmpSessions()
  flush()
  advance(1000)
  eq(attempts, 2)
  finish(
    collab,
    { code = 0, stdout = '{"hosts":[{"instanceId":"one","cwd":"project","sessionName":"Reopened host"}]}' }
  )
  eq(sidebar_text():find("Reopened host", 1, true) ~= nil, true)
  advance(499)
  eq(attempts, 2)
  advance(1)
  eq({ attempts, #timers }, { 3, 1 })

  local other = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(0, other)
  finish(collab, ok)
  advance(20000)
  eq({ attempts, timers[1].due }, { 3, nil })
  vim.cmd.OmpSessions()
  flush()
  eq({ attempts, #timers }, { 4, 1 })
  vim.cmd.close()
  finish(collab, ok)
  advance(20000)
  eq({ attempts, timers[1].due }, { 4, nil })
end

T["manual refresh bypasses backoff and shares a pending Collab response"] = function()
  transcript("first", "Original title")
  vim.cmd.OmpSessions()
  finish(collab, { code = 1 })
  finish(leases, lease_ok)
  transcript("first", "Updated by manual refresh")
  local press_r = vim.fn.maparg("r", "n", false, true).callback
  press_r()
  flush()
  eq({ attempts, #leases }, { 2, 1 })
  press_r()
  finish(leases, lease_ok)
  eq({ attempts, #leases }, { 2, 1 })
  finish(collab, ok)
  finish(leases, lease_ok)
  eq(sidebar_text():find("Updated by manual refresh", 1, true) ~= nil, true)
  focus(false)
  transcript("first", "Updated while unfocused")
  press_r()
  flush()
  eq({ attempts, #leases }, { 3, 1 })
  finish(leases, lease_ok)
  eq(sidebar_text():find("Updated while unfocused", 1, true) ~= nil, true)
  finish(collab, {
    code = 0,
    stdout = '{"hosts":[{"instanceId":"one","cwd":"project","sessionName":"Manual host"}]}',
  })
  eq(sidebar_text():find("Manual host", 1, true) ~= nil, true)
  eq(timers[1].due, nil)
end

T["cancels ownership batches on focus loss without replacing cached history"] = function()
  transcript("cached", "Cached history")
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)
  for i = 1, 60 do
    transcript(string.rep("a", 120) .. i, "New history")
  end
  advance(10000)
  eq(#leases, 1)
  focus(false)
  finish(leases, lease_ok)
  eq({ #leases, sidebar_text():find("Cached history", 1, true) ~= nil }, { 0, true })
  eq(sidebar_text():find("New history", 1, true), nil)
  focus(true)
  eq(#leases, 1)
  finish(leases, lease_ok)
  eq(#leases, 1)
  finish(leases, lease_ok)
  eq(sidebar_text():find("New history", 1, true) ~= nil, true)
end

T["resumes history without replacing the sidebar when the opener returns to it"] = function()
  omp.setup({ opener = "wincmd p" })
  transcript("saved", "Saved history")
  vim.fn.jobstart = function(args, opts)
    if args[1] ~= omp.config.exe then
      return jobstart(args, opts)
    end
    terminal_job = jobstart(terminal_cmd, opts)
    return terminal_job
  end
  local editor = api.nvim_get_current_win()
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  finish(collab, ok)
  finish(leases, lease_ok)
  select_row("^○ Saved history$")
  vim.fn.maparg("<CR>", "n", false, true).callback()
  finish(leases, lease_ok)

  eq(api.nvim_get_current_win() ~= editor, true)
  eq(vim.bo.buftype, "terminal")
  eq(api.nvim_win_get_buf(side), side_buf)
end

T["shows a hidden running console without replacing the sidebar when the opener returns to it"] = function()
  omp.setup({ opener = "enew" })
  local c = assert(console.open(terminal_cmd, root))
  terminal_job = c.job
  vim.cmd("stopinsert | hide enew")
  local editor = api.nvim_get_current_win()
  omp.setup({ opener = "wincmd p" })
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  finish(collab, ok)
  select_row("^● ")
  vim.fn.maparg("<CR>", "n", false, true).callback()

  eq(api.nvim_get_current_win() ~= editor, true)
  eq(api.nvim_get_current_buf(), c.buf)
  eq(api.nvim_win_get_buf(side), side_buf)
end

T["lists a console as hidden once its window shows another buffer with the prompt open"] = function()
  vim.cmd.OmpSessions()
  local side_buf = api.nvim_get_current_buf()
  finish(collab, ok)
  vim.cmd("wincmd p")
  local c = assert(console.open(terminal_cmd, root))
  terminal_job = c.job
  vim.cmd("stopinsert")
  require("omp_term.prompt").open(c)
  flush()
  assert(c.height_win)
  local function visibility()
    return table.concat(api.nvim_buf_get_lines(side_buf, 0, -1, false), "\n"):match("unknown · (%a+)")
  end
  eq(visibility(), "shown")
  -- The sidebar redraws before the hidden window goes away.
  require("omp_term.sidebar").changed()
  api.nvim_win_set_buf(assert(console.win_of(c.buf)), api.nvim_create_buf(true, true))
  local first
  vim.schedule(function()
    first = visibility()
  end)
  flush()
  eq(first, "hidden")
  eq(visibility(), "hidden")
end

T["lists saved history without a cancellation predicate"] = function()
  transcript("saved", "Saved history")
  local history
  require("omp_term.sessions").list({}, function(result)
    history = result
  end)
  flush()
  finish(leases, lease_ok)
  eq(history[1].name, "Saved history")
end

T["closes a transcript when an in-flight read loses its visible sidebar"] = function()
  transcript("large", "Large transcript", { string.rep("x", 40000), '{"type":"message"}' })
  local open, read, close = mock_uv.fs_open, mock_uv.fs_read, mock_uv.fs_close
  local opened, closed, reads, pending = 0, 0, 0, nil
  mock_uv.fs_open = function(...)
    opened = opened + 1
    return open(...)
  end
  mock_uv.fs_read = function(fd, size, offset, callback)
    reads = reads + 1
    if reads == 2 then
      pending = function()
        read(fd, size, offset, callback)
      end
      return true
    end
    return read(fd, size, offset, callback)
  end
  mock_uv.fs_close = function(...)
    closed = closed + 1
    return close(...)
  end
  vim.cmd.OmpSessions()
  flush()
  finish(leases, lease_ok)
  eq({ opened, closed, reads }, { 2, 1, 2 })
  vim.cmd.tabnew()
  flush()
  pending()
  flush()
  eq({ opened, closed, reads }, { 2, 2, 2 })
end

T["paces the next history scan from completion even when ownership is slow"] = function()
  transcript("first", "First title")
  vim.cmd.OmpSessions()
  flush()
  finish(collab, ok)
  advance(14000)
  transcript("next", "Later title")
  finish(leases, lease_ok)
  eq(sidebar_text():find("Later title", 1, true), nil)
  advance(9999)
  eq(#leases, 0)
  advance(1)
  finish(leases, lease_ok)
  eq(sidebar_text():find("Later title", 1, true) ~= nil, true)
end

T["keeps a detached transcript under Running even when no lease is reported"] = function()
  vim.env.PI_CODING_AGENT_DIR = root
  transcript("detached", "Detached title")
  local crumbs = vim.fs.joinpath(root, "terminal-sessions")
  vim.fn.mkdir(crumbs)
  vim.fn.writefile({ root, vim.fs.joinpath(root, "date_detached.jsonl") }, vim.fs.joinpath(crumbs, "detached"))
  hosts[1] = { id = "host", pid = 101, cwd = root, cmd = { "--profile", "default" }, terminal_id = "detached" }

  vim.cmd.OmpSessions()
  finish(collab, ok)
  local text = sidebar_text()
  eq(text:find("● Detached title", 1, true) ~= nil, true)
  eq(text:find("○ Detached title", 1, true), nil)
end

T["merges a wrapped Collab host after its ancestry arrives without duplicating the running row"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  vim.cmd.OmpSessions()
  local response = {
    code = 0,
    stdout = vim.json.encode({
      hosts = { { pid = 103, instanceId = "one", cwd = root, sessionName = "Wrapped host", busy = true } },
    }),
  }
  finish(collab, response)
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":101}' })
  local text = sidebar_text()
  eq(select(2, text:gsub("●", "")), 1)
  eq(text:find("busy · detached", 1, true) ~= nil, true)
  advance(10000)
  finish(collab, response)
  eq(#ancestry, 0)
end

local function press(key)
  vim.fn.maparg(key, "n", false, true).callback()
  flush()
end

local function answer(text)
  vim.ui.input = function(opts, callback)
    callback(text)
    answer(nil)
    _G.asked = opts.default
  end
end

T["groups sessions by repository, folding all but the current one"] = function()
  local base = vim.fs.normalize(assert(uv.fs_realpath(root)))
  local app, other = base .. "/src/me/app", base .. "/src/me/other"
  -- Outside git, and not a removed worktree although its path looks like one.
  local linked, plain = base .. "/wt/me/app/linked", base .. "/archive/me/app/plain"
  for _, dir in ipairs({ app .. "/.git", other .. "/.git", linked, plain }) do
    vim.fn.mkdir(dir, "p")
  end
  vim.fn.writefile({ "gitdir: ../../../../src/me/app/.git/worktrees/linked" }, linked .. "/.git")
  for id, cwd in pairs({
    main = app,
    linked = linked,
    removed = base .. "/wt/me/app/removed",
    other = other,
    plain = plain,
  }) do
    local header = vim.json.encode({ type = "session", id = id, cwd = cwd, title = id })
    vim.fn.writefile({ header, '{"type":"message"}' }, base .. "/date_" .. id .. ".jsonl")
  end
  local function publish_busy(busy)
    return {
      code = 0,
      stdout = vim.json.encode({
        hosts = {
          { instanceId = "one", cwd = other, sessionName = "Working", busy = busy },
          { instanceId = "two", cwd = other, sessionName = "Asking", inputRequired = not busy },
        },
      }),
    }
  end
  require("omp_term.sidebar")
  local cwd = vim.fn.getcwd()
  test.finally(function()
    vim.cmd.cd(cwd)
  end)
  vim.cmd.cd(app)
  vim.cmd.OmpSessions()
  finish(collab, publish_busy(true))
  finish(leases, lease_ok)

  local function line_of(text)
    for i, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
      if line == text then
        return i
      end
    end
    error("no line: " .. text .. "\n" .. sidebar_text())
  end
  local function closed(text)
    return vim.fn.foldclosed(line_of(text)) ~= -1
  end
  eq({ closed("app (3)"), closed("other (1)"), closed("plain (1)") }, { false, true, true })
  eq(closed("other (2) · busy"), true)
  for _, id in ipairs({ "main", "linked", "removed" }) do
    eq(closed("○ " .. id), false)
  end
  local detail = api.nvim_buf_get_lines(0, line_of("○ removed"), line_of("○ removed") + 1, false)[1]
  eq(detail:find("^  removed · ") ~= nil, true)

  api.nvim_win_set_cursor(0, { line_of("app (3)"), 0 })
  press("<CR>")
  api.nvim_win_set_cursor(0, { line_of("other (1)"), 0 })
  press("<CR>")
  eq({ closed("○ main"), closed("○ other") }, { true, false })
  press("x")
  eq(closed("○ other"), false)
  -- Closing from a row leaves the cursor on that hidden line; <CR> must act on the header that is shown.
  select_row("^○ other$")
  vim.cmd("normal! zc")
  press("<CR>")
  eq({ vim.bo.filetype, closed("○ other") }, { "omp-sessions", false })
  api.nvim_win_set_cursor(0, { line_of("other (1)"), 0 })

  -- Replaced lines and another buffer in the window must not lose the folds.
  advance(10000)
  finish(collab, publish_busy(false))
  eq(closed("other (2) · input required"), true)
  eq({ closed("○ main"), closed("○ other"), closed("○ plain") }, { true, false, true })
  eq(api.nvim_get_current_line(), "other (1)")
  require("omp_term.sidebar").open_content("only | enew")
  vim.cmd("wincmd p")
  eq(vim.bo.filetype, "omp-sessions")
  eq({ closed("○ main"), closed("○ other"), closed("○ plain") }, { true, false, true })
end

T["looks for a repository without blocking the sidebar"] = function()
  local base = vim.fs.normalize(assert(uv.fs_realpath(root)))
  local app = base .. "/slow/app"
  vim.fn.mkdir(app .. "/.git", "p")
  vim.fn.mkdir(app .. "/sub", "p")
  local stat, held = mock_uv.fs_stat, {}
  mock_uv.fs_stat = function(path, callback)
    if path:find("/slow/", 1, true) then
      assert(callback, "a synchronous lookup blocks the editor: " .. path)
      held[#held + 1] = function()
        stat(path, callback)
      end
      return true
    end
    return stat(path, callback)
  end
  require("omp_term.sidebar")
  local cwd = vim.fn.getcwd()
  test.finally(function()
    vim.cmd.cd(cwd)
  end)
  vim.cmd.cd(app .. "/sub")
  vim.cmd.OmpSessions()
  finish(collab, {
    code = 0,
    stdout = vim.json.encode({
      hosts = {
        { instanceId = "one", cwd = app .. "/sub", sessionName = "Working" },
        { instanceId = "two", cwd = base .. "/slow/gone", sessionName = "Elsewhere" },
      },
    }),
  })
  eq(sidebar_text():find("\nsub (1)\n", 1, true) ~= nil, true)
  while #held > 0 do
    -- A lookup that gets no answer may hold only one of libuv's few workers.
    eq(#held, 1)
    table.remove(held, 1)()
    flush()
  end
  eq(sidebar_text():find("\napp (1)\n", 1, true) ~= nil, true)
  eq(vim.fn.foldclosed(vim.fn.search("^app (1)$", "cw")), -1)
end

T["finds local repositories while a share does not answer"] = function()
  local base = vim.fs.normalize(assert(uv.fs_realpath(root)))
  local app = base .. "/app"
  vim.fn.mkdir(app .. "/.git", "p")
  vim.fn.mkdir(app .. "/sub", "p")
  local stat = mock_uv.fs_stat
  mock_uv.fs_stat = function(path, callback)
    if callback and path:find("stalled", 1, true) then
      return true
    end
    return stat(path, callback)
  end
  require("omp_term.sidebar")
  local cwd = vim.fn.getcwd()
  test.finally(function()
    vim.cmd.cd(cwd)
  end)
  vim.cmd.cd(app .. "/sub")
  vim.cmd.OmpSessions()
  finish(collab, {
    code = 0,
    stdout = vim.json.encode({
      hosts = {
        { instanceId = "one", cwd = "//stalled/share/work", sessionName = "Away" },
        { instanceId = "two", cwd = app .. "/sub", sessionName = "Working" },
        { instanceId = "three", cwd = app, sessionName = "Main" },
      },
    }),
  })
  flush()
  eq(sidebar_text():find("\napp (2)\n", 1, true) ~= nil, true)
  eq(vim.fn.foldclosed(vim.fn.search("^app (2)$", "cw")), -1)
end

T["leaves the only libuv worker to the history"] = function()
  local threads = vim.env.UV_THREADPOOL_SIZE
  vim.env.UV_THREADPOOL_SIZE = "1"
  test.finally(function()
    vim.env.UV_THREADPOOL_SIZE = threads
  end)
  local stat, stalled = mock_uv.fs_stat, {}
  mock_uv.fs_stat = function(path, callback)
    if callback and path:find("stalled", 1, true) then
      -- A lookup on an unresponsive share would take the only worker.
      stalled[#stalled + 1] = path
      return true
    end
    return stat(path, callback)
  end
  vim.cmd.OmpSessions()
  finish(collab, {
    code = 0,
    stdout = vim.json.encode({
      hosts = { { instanceId = "one", cwd = "//stalled/share/work", sessionName = "Away" } },
    }),
  })
  transcript("saved", "Saved history")
  press("r")
  while #leases > 0 do
    finish(leases, lease_ok)
  end
  eq(sidebar_text():find("○ Saved history", 1, true) ~= nil, true)
  eq(stalled, {})
end

T["follows a repository moved while the sidebar knows its old location"] = function()
  local base = vim.fs.normalize(assert(uv.fs_realpath(root)))
  local before, after = base .. "/old/me/app", base .. "/new/me/app"
  vim.fn.mkdir(before .. "/.git", "p")
  vim.fn.mkdir(base .. "/new/me", "p")
  local function session(id, cwd)
    local header = vim.json.encode({ type = "session", id = id, cwd = cwd, title = id })
    vim.fn.writefile({ header, '{"type":"message"}' }, base .. "/date_" .. id .. ".jsonl")
  end
  session("before", before)
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)
  flush()
  eq(sidebar_text():find("\napp (1)\n", 1, true) ~= nil, true)

  assert(uv.fs_rename(before, after))
  session("after", after)
  press("r")
  while #leases > 0 do
    finish(leases, lease_ok)
  end
  flush()
  eq(sidebar_text():find("\napp (2)\n", 1, true) ~= nil, true)
end

T["keeps the sidebar's window options out of windows split from it"] = function()
  local names =
    { "number", "statuscolumn", "foldcolumn", "foldmethod", "foldminlines", "foldtext", "fillchars", "winhighlight" }
  local function options()
    local out = {}
    for _, name in ipairs(names) do
      out[name] = vim.wo[name]
    end
    return out
  end
  vim.wo.number, vim.wo.statuscolumn, vim.wo.foldminlines = true, "%l ", 10
  test.finally(function()
    vim.wo.number, vim.wo.statuscolumn, vim.wo.foldminlines = false, "", 1
  end)
  local expected = options()
  vim.cmd.OmpSessions()
  eq(vim.wo.foldminlines, 1)
  require("omp_term.sidebar").open_content("only")
  eq(vim.bo.filetype, "")
  eq(options(), expected)
  vim.cmd("only | enew")
  eq(options(), expected)
end

T["opens with widened glyphs and lets 'ambiwidth' change meanwhile"] = function()
  test.finally(function()
    vim.fn.setcellwidths({})
    vim.o.ambiwidth = "single"
  end)
  vim.cmd.OmpSessions()
  vim.o.ambiwidth = "double"
  vim.cmd.OmpSessions()
  vim.cmd.OmpSessions()
  eq(vim.bo.filetype, "omp-sessions")
  vim.cmd.OmpSessions()
  vim.fn.setcellwidths({ { 0x25a0, 0x25ff, 2 } })
  vim.cmd.OmpSessions()
  eq(vim.bo.filetype, "omp-sessions")
  eq(vim.wo.fillchars:match("foldclose:([^,]*)"), "+")
end

T["keeps notes colored after a colorscheme drops a definition made before the sidebar loaded"] = function()
  -- A child of its own: the default link must not have been set before.
  local child = test.new_child_neovim()
  child.start({ "-u", "NONE" })
  test.finally(child.stop)
  child.lua([[
    vim.opt.runtimepath:prepend(vim.fn.getcwd())
    vim.cmd("highlight OmpSessionsNote guifg=#ff00ff")
    require("omp_term.sidebar")
  ]])
  eq(child.lua_get("vim.api.nvim_get_hl(0, { name = 'OmpSessionsNote' }).fg"), 0xff00ff)
  child.cmd("colorscheme quiet")
  eq(child.lua_get("vim.api.nvim_get_hl(0, { name = 'OmpSessionsNote' }).link"), "DiagnosticWarn")
end

T["keeps a mark and a note on a conversation as it moves from History to Running"] = function()
  transcript("waiting", "Waiting session")
  transcript("other", "Other session")
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)
  select_row("^○ Waiting session$")
  press("x")
  answer("  ask again\non Monday ")
  press("c")
  eq(vim.fn.search("^○ ★ Waiting session\\n.*\\n  » ask again$", "cw") > 0, true)
  local row = vim.fn.search("^  » ask again$", "cw") - 1
  local ns = api.nvim_create_namespace("omp_term_sessions")
  local marks = api.nvim_buf_get_extmarks(0, ns, { row, 0 }, { row, -1 }, { details = true })
  eq(marks[1][4].hl_group, "OmpSessionsNote")
  eq(sidebar_text():find("○ Other session", 1, true) ~= nil, true)

  -- Another editor shows the same notes: nothing is left in memory.
  package.loaded["omp_term.notes"] = nil
  vim.cmd.OmpSessions()
  package.loaded["omp_term.sidebar"] = nil
  vim.cmd.OmpSessions()
  finish(collab, {
    code = 0,
    stdout = '{"hosts":[{"instanceId":"one","sessionId":"waiting","cwd":"project","sessionName":"Waiting session","busy":false}]}',
  })
  finish(leases, lease_ok)
  eq(vim.fn.search("^● ★ Waiting session\\n  idle · collab · project\\n  » ask again$", "cw") > 0, true)

  -- Cancelling keeps the note; an empty answer removes it, here from the note's own line.
  vim.fn.search("^  » ", "cw")
  press("c")
  eq(_G.asked, "ask again")
  eq(sidebar_text():find("» ask again", 1, true) ~= nil, true)
  answer("")
  press("c")
  eq(sidebar_text():find("»", 1, true), nil)
  eq(api.nvim_get_current_line(), "● ★ Waiting session")
  press("x")
  eq(sidebar_text():find("★", 1, true), nil)
end

local function hold_note_write()
  local script = vim.fs.joinpath(root, "write_note.lua")
  local ready = vim.fs.joinpath(root, "writer-ready")
  local proceed = vim.fs.joinpath(root, "writer-proceed")
  local worker = [[
    vim.opt.runtimepath:prepend(vim.uv.cwd())
    local rename = vim.uv.fs_rename
    vim.uv.fs_rename = function(...)
      assert(vim.uv.fs_mkdir(arg[1], 448))
      assert(vim.wait(5000, function()
        return vim.uv.fs_stat(arg[2]) ~= nil
      end, 10))
      return rename(...)
    end
    vim.notify = error
    require("omp_term.notes").set_text("elsewhere", "theirs")
  ]]
  assert(vim.fn.writefile(vim.split(worker, "\n"), script) == 0)
  note_writer = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", script, ready, proceed })
  assert(vim.wait(5000, function()
    return uv.fs_stat(ready) ~= nil or note_writer:is_closing()
  end, 10))
  if note_writer:is_closing() then
    local result = note_writer:wait()
    note_writer = nil
    error(result.stderr)
  end
  return proceed
end

T["saves independent changes without waiting for a paused editor"] = function()
  transcript("saved", "Saved history")
  transcript("elsewhere", "Other history")
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)

  local proceed = hold_note_write()
  vim.wait(1100, function()
    return false
  end, 50)
  select_row("^○ Saved history$")
  answer("mine")
  press("c")
  eq(sidebar_text():find("» mine", 1, true) ~= nil, true)
  select_row("^○ Other history$")
  press("x")
  eq(sidebar_text():find("★ Other history", 1, true) ~= nil, true)
  eq(sidebar_text():find("» theirs", 1, true), nil)

  assert(uv.fs_mkdir(proceed, 448))
  local result = note_writer:wait()
  note_writer = nil
  assert(result.code == 0, result.stderr)
  press("r")
  eq(vim.fn.search("^○ ★ Other history\\n.*\\n  » theirs$", "cw") > 0, true)
  eq(vim.fn.search("^○ Saved history\\n.*\\n  » mine$", "cw") > 0, true)
end

T["can save a note after another editor is killed during its save"] = function()
  transcript("elsewhere", "Other history")
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)
  select_row("^○ Other history$")
  answer("previous")
  press("c")

  hold_note_write()
  note_writer:kill(9)
  local result = note_writer:wait()
  note_writer = nil
  eq(result.signal, 9)

  press("r")
  eq(sidebar_text():find("» previous", 1, true) ~= nil, true)
  eq(sidebar_text():find("» theirs", 1, true), nil)
  select_row("^○ Other history$")
  answer("next")
  press("c")
  eq(sidebar_text():find("» next", 1, true) ~= nil, true)
end

T["never overwrites a note it cannot read and can still change its mark"] = function()
  transcript("saved", "Saved history")
  vim.cmd.OmpSessions()
  finish(collab, ok)
  finish(leases, lease_ok)
  local file = require("omp_term.state").path("notes/" .. vim.fn.sha256("saved") .. ".json")
  vim.fn.mkdir(vim.fs.dirname(file), "p")
  vim.fn.writefile({ "{broken" }, file)

  local save_errors = 0
  vim.notify = function(message, level)
    eq(level, vim.log.levels.ERROR)
    if message:find("note not saved", 1, true) then
      save_errors = save_errors + 1
    end
  end
  select_row("^○ Saved history$")
  answer("replacement")
  press("c")
  eq(vim.fn.readfile(file), { "{broken" })
  eq(save_errors, 1)
  press("x")
  eq(sidebar_text():find("★ Saved history", 1, true) ~= nil, true)
  eq(vim.fn.readfile(file), { "{broken" })
  eq(save_errors, 1)
end

T["refuses a note on a row without a conversation"] = function()
  vim.cmd.OmpSessions()
  finish(collab, {
    code = 0,
    stdout = '{"hosts":[{"instanceId":"one","cwd":"project","sessionName":"Unsaved"},{"instanceId":"two","sessionId":"","cwd":"project","sessionName":"Empty"}]}',
  })
  local warnings = 0
  vim.notify = function(_, level)
    eq(level, vim.log.levels.WARN)
    warnings = warnings + 1
  end
  for _, line in ipairs({ "^● Unsaved$", "^● Empty$", "^Running$" }) do
    select_row(line)
    press("x")
    press("c")
  end
  eq(warnings, 6)
  eq(vim.uv.fs_stat(require("omp_term.state").path("notes")), nil)
end

T["retries failed ancestry queries but remembers a dead parent while its child remains published"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  local response = {
    code = 0,
    stdout = vim.json.encode({ hosts = { { pid = 103, instanceId = "one", cwd = root, sessionName = "Other host" } } }),
  }
  vim.cmd.OmpSessions()
  finish(collab, response)
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":false}' })
  advance(10000)
  finish(collab, response)
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":0}' })
  eq(sidebar_text():find("unknown · collab", 1, true) ~= nil, true)
  advance(10000)
  finish(collab, response)
  eq(#ancestry, 0)

  advance(10000)
  finish(collab, ok)
  advance(10000)
  finish(collab, response)
  finish(ancestry, { code = 0, stdout = '{"103":101}' })
  eq(sidebar_text():find("unknown · collab", 1, true), nil)
  eq(sidebar_text():find("● Other host\n  unknown · detached", 1, true) ~= nil, true)
end

--- Answer the poll in flight: name -> "busy", "idle" or "input", in the given order.
local function publish(...)
  local list = {}
  for _, s in ipairs({ ... }) do
    list[#list + 1] = {
      instanceId = s[1],
      sessionName = s[1],
      cwd = root,
      pid = s[3],
      busy = s[2] == "busy",
      inputRequired = s[2] == "input",
    }
  end
  finish(collab, { code = 0, stdout = vim.json.encode({ hosts = list }) })
end

--- Record notifications and the sessions opened from outside this editor.
local function record()
  local log = {}
  vim.notify = function(message)
    log[#log + 1] = message
  end
  attach.join = function(h)
    log[#log + 1] = "join " .. h.instanceId
  end
  console.reattach = function(h)
    log[#log + 1] = "reattach " .. h.id
  end
  return function(expected)
    eq(log, expected)
    for i = #log, 1, -1 do
      log[i] = nil
    end
  end
end

T["notifies once per change without a sidebar or focus, and only when enabled"] = function()
  local expect = record()
  omp.setup({ notify = true })
  flush()
  focus(false)
  eq(attempts, 1)
  publish({ "a", "busy" }, { "b", "idle" }, { "c", "input" })
  expect({})
  advance(10000)
  publish({ "a", "input" }, { "b", "busy" }, { "c", "input" }, { "new", "input" })
  expect({ "omp: a needs your input", "omp: new needs your input" })
  advance(10000)
  finish(collab, { code = 1 })
  advance(20000)
  eq(attempts, 4)
  publish({ "a", "busy" }, { "b", "idle" }, { "c", "idle" })
  expect({ "omp: b finished", "omp: c finished" })
  advance(10000)
  publish({ "a", "busy" }, { "b", "idle" }, { "c", "idle" })
  expect({})

  omp.setup({ notify = false })
  advance(30000)
  eq({ attempts, timers[1].due }, { 5, nil })
end

T["passes a timeout per kind of notification, and none when unset"] = function()
  local timeouts = {}
  vim.notify = function(message, _, opts)
    timeouts[message] = opts == nil and "default" or opts.timeout
  end
  omp.setup({ notify = true, notify_timeout = 5000 })
  flush()
  eq(vim.tbl_count(timeouts), 1)
  timeouts = {}
  publish({ "a", "busy" }, { "b", "busy" })
  advance(10000)
  publish({ "a", "input" }, { "b", "idle" })
  eq(timeouts, { ["omp: a needs your input"] = "default", ["omp: b finished"] = "default" })

  omp.config.notify_timeout = { input = 15000, finished = 8000 }
  advance(10000)
  publish({ "a", "busy" }, { "b", "busy" })
  advance(10000)
  publish({ "a", "input" }, { "b", "idle" })
  eq(timeouts, { ["omp: a needs your input"] = 15000, ["omp: b finished"] = 8000 })
end

T["keeps quiet about the console under the cursor and jumps to input before finished sessions"] = function()
  local c = assert(console.open(terminal_cmd, root))
  terminal_job = c.job
  vim.cmd("stopinsert")
  local pid = vim.fn.jobpid(c.job)
  hosts[1] = { id = "host", pid = 101, cwd = root, cmd = {} }
  local expect = record()
  omp.setup({ notify = true })
  flush()
  publish({ "here", "busy", pid }, { "detached", "busy", 101 }, { "far", "busy" })
  advance(10000)
  publish({ "here", "input", pid }, { "detached", "idle", 101 }, { "far", "input" })
  expect({ "omp: detached finished", "omp: far needs your input" })

  vim.cmd.OmpNext()
  publish({ "here", "input", pid }, { "detached", "idle", 101 }, { "far", "input" })
  expect({ "join far" })
  vim.cmd.OmpNext()
  publish({ "here", "input", pid }, { "detached", "idle", 101 }, { "far", "busy" })
  expect({ "reattach host" })

  vim.cmd.enew()
  vim.cmd.OmpNext()
  publish({ "here", "input", pid }, { "detached", "input", 101 }, { "far", "busy" })
  eq(api.nvim_get_current_buf(), c.buf)
  expect({ "omp: detached needs your input" })
  vim.cmd.OmpNext()
  publish({ "here", "input", pid }, { "detached", "input", 101 }, { "far", "busy" })
  expect({ "reattach host" })
end

T["offers a finished console until it is looked at, with notifications off"] = function()
  local c = assert(console.open(terminal_cmd, root))
  terminal_job = c.job
  vim.cmd("stopinsert | enew")
  local pid = vim.fn.jobpid(c.job)
  local expect = record()
  local function next_when(state)
    clock = clock + 1000
    vim.cmd.OmpNext()
    publish({ "one", state, pid })
  end
  next_when("busy")
  expect({ "omp: no other session is waiting" })
  next_when("idle")
  eq(api.nvim_get_current_buf(), c.buf)
  vim.cmd.enew()

  next_when("busy")
  clock = clock + 10000
  vim.cmd.OmpSessions()
  flush()
  publish({ "one", "idle", pid })
  vim.cmd.OmpSessions()
  clock = clock + 1000
  vim.cmd.buffer(c.buf)
  vim.cmd.enew()
  expect({ "omp: no other session is waiting" })
  next_when("idle")
  eq(api.nvim_get_current_buf() ~= c.buf, true)
  expect({ "omp: no other session is waiting" })
end

T["does not offer a viewed completion after detach, but offers a later completion"] = function()
  -- Keep the host socket under the Unix path length limit.
  persistent_state = vim.fn.has("win32") == 1 and vim.fn.tempname() or assert(uv.fs_mkdtemp("/tmp/omp-XXXXXX"))
  vim.env.XDG_STATE_HOME = persistent_state
  omp.setup({ opener = "enew", checktime = false })
  local cmd = vim.list_extend(vim.deepcopy(terminal_cmd), { "-i", "NONE", "-c", "lua print('ready')" })
  persistent_host = assert(host.spawn(cmd, root, nil, nil, { 80, 24 }))
  hosts[1] = persistent_host
  local expect = record()
  console.reattach = reattach
  local function next_when(state)
    clock = clock + 1000
    vim.cmd.OmpNext()
    publish({ "one", state, persistent_host.omp_pid })
  end

  omp.setup({ notify = true })
  flush()
  publish({ "one", "busy", persistent_host.omp_pid })
  advance(10000)
  publish({ "one", "idle", persistent_host.omp_pid })
  expect({ "omp: one finished" })
  clock = clock + 1000
  vim.cmd.OmpReattach()
  eq(console.current().host.id, persistent_host.id)
  vim.cmd("stopinsert | OmpDetach")
  eq(console.current(), nil)
  next_when("idle")
  expect({ "omp: no other session is waiting" })

  next_when("busy")
  expect({ "omp: no other session is waiting" })
  next_when("idle")
  eq(console.current().host.id, persistent_host.id)
  expect({})
  vim.cmd("stopinsert | enew")
  next_when("idle")
  expect({ "omp: no other session is waiting" })
end

T["retries an unread remote completion when the Collab link fails"] = function()
  local expect = record()
  attach.join = join
  local links = {}
  vim.system = function(argv, _, callback)
    eq({ argv[2], argv[3], argv[4], argv[5] }, { "collab", "link", "remote", "--json" })
    links[#links + 1] = callback
  end
  console.open = function()
    local c = assert(open(terminal_cmd, root))
    terminal_job = c.job
    return c
  end
  local function next_when(state)
    clock = clock + 1000
    vim.cmd.OmpNext()
    publish({ "remote", state })
  end

  next_when("busy")
  expect({ "omp: no other session is waiting" })
  next_when("idle")
  finish(links, { code = 1, stderr = "temporary link failure" })
  expect({ "omp: temporary link failure" })
  eq(console.current(), nil)

  next_when("idle")
  finish(links, { code = 0, stdout = '{"url":"test://remote"}' })
  eq(api.nvim_get_current_buf(), console.current().buf)
  -- Closing the replica would discard its buffer-local visit, so leave it open but move away.
  vim.cmd("stopinsert | enew")
  next_when("idle")
  expect({ "omp: no other session is waiting" })
  eq(#links, 0)
end

T["keeps a notification when the next poll fails before ancestry arrives"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  local expect = record()
  omp.setup({ notify = true })
  flush()
  publish({ "one", "busy", 103 })
  advance(10000)
  publish({ "one", "input", 103 })
  expect({})
  advance(10000)
  finish(collab, { code = 1 })
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":101}' })
  expect({ "omp: one needs your input" })
end

T["waits for ancestry instead of joining its own detached session, and reports a failed check"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  local expect = record()
  vim.cmd.OmpNext()
  publish({ "one", "input", 103 })
  expect({})
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":101}' })
  expect({ "reattach legacy" })
  vim.cmd.OmpNext()
  finish(collab, { code = 1 })
  expect({ "omp: could not check which sessions are waiting" })
end

T["waits for the ancestry the open sidebar asked for before jumping"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  vim.cmd.OmpSessions()
  flush()
  publish()
  local expect = record()
  vim.cmd.OmpNext()
  publish({ "one", "input", 103 })
  expect({})
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":101}' })
  expect({ "reattach legacy" })
end

T["keeps the ancestry a poll overtook instead of asking again"] = function()
  hosts[1] = { id = "legacy", pid = 101, cwd = root, cmd = {} }
  vim.cmd.OmpSessions()
  flush()
  publish()
  local expect = record()
  vim.cmd.OmpNext()
  publish({ "one", "input", 103 })
  advance(10000)
  publish({ "one", "input", 103 })
  expect({})
  finish(ancestry, { code = 0, stdout = '{"103":102,"102":101}' })
  eq(#ancestry, 0)
  expect({ "reattach legacy" })
end

T["goes to its own session after an omp started inside it took over the breadcrumb"] = function()
  vim.env.PI_CODING_AGENT_DIR = root
  transcript("own", "Own session")
  transcript("nested", "Nested session")
  local crumbs = vim.fs.joinpath(root, "terminal-sessions")
  vim.fn.mkdir(crumbs)
  vim.fn.writefile({ root, vim.fs.joinpath(root, "date_nested.jsonl") }, vim.fs.joinpath(crumbs, "shared"))
  hosts[1] = {
    id = "host",
    pid = 100,
    omp_pid = 101,
    cwd = root,
    cmd = { "--profile", "default" },
    terminal_id = "shared",
  }
  local response = {
    code = 0,
    stdout = vim.json.encode({
      hosts = {
        { pid = 105, instanceId = "b", sessionId = "nested", sessionName = "Nested session", cwd = root, busy = false },
        {
          pid = 102,
          instanceId = "a",
          sessionId = "own",
          sessionName = "Own session",
          cwd = root,
          inputRequired = true,
        },
      },
    }),
  }
  local expect = record()
  -- The nested omp runs below the session itself, or below a daemon that another session started.
  for _, above_nested in ipairs({ 102, 900 }) do
    package.loaded["omp_term.sidebar"] = nil
    vim.cmd.OmpNext()
    finish(collab, response)
    local parents = { ["102"] = 101, ["101"] = 100, ["100"] = 0, ["105"] = 104, ["104"] = above_nested, ["900"] = 0 }
    finish(ancestry, { code = 0, stdout = vim.json.encode(parents) })
    expect({ "reattach host" })
  end

  vim.cmd.OmpSessions()
  flush()
  local text = sidebar_text()
  eq(text:find("● Own session\n  input required · detached", 1, true) ~= nil, true)
  eq(text:find("● Nested session\n  idle · collab", 1, true) ~= nil, true)
  eq(select(2, text:gsub("●", "")), 2)
  -- Another console needs no second look at the same processes.
  hosts[2] = { id = "later", pid = 200, omp_pid = 201, cwd = root, cmd = {} }
  vim.cmd.OmpNext()
  finish(collab, response)
  eq(#ancestry, 0)
  expect({ "reattach host" })
end

T["does not join a session whose owner could not be checked"] = function()
  hosts[1] = { id = "host", pid = 100, omp_pid = 101, cwd = root, cmd = {} }
  local expect = record()
  vim.cmd.OmpNext()
  publish({ "one", "input", 102 })
  finish(ancestry, { code = 1 })
  expect({ "omp: could not check whether the waiting session is already open here" })
  vim.cmd.OmpNext()
  publish({ "one", "input", 102 })
  finish(ancestry, { code = 0, stdout = '{"102":101,"101":100,"100":0}' })
  expect({ "reattach host" })
  vim.cmd.OmpNext()
  publish({ "elsewhere", "input", 302 })
  finish(ancestry, { code = 0, stdout = '{"302":301,"301":0}' })
  expect({ "join elsewhere" })
end

return T
