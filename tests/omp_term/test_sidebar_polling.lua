local test = require("mini.test")
local eq = test.expect.equality
local api, uv = vim.api, vim.uv
local omp = require("omp_term")
local original_config = vim.deepcopy(omp.config)
local notify = vim.notify
local host = package.loaded["omp_term.host"]
local mock_io
local clock, extra_ns, timers, slices, collab, leases, attempts, fail_spawn, root
local ok = { code = 0, stdout = '{"hosts":[]}' }
local lease_ok = { code = 0, stdout = '{"held":[],"unknown":[]}' }

local function flush()
  -- Reconciliation, scan slices and process completions can each enqueue another callback.
  for _ = 1, 5 do
    local done = false
    vim.schedule(function()
      done = true
    end)
    assert(vim.wait(1000, function()
      return done
    end, 1))
  end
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
      clock, extra_ns, attempts, fail_spawn = 0, 0, 0, false
      timers, slices, collab, leases = {}, {}, {}, {}
      root = vim.fn.tempname()
      vim.fn.mkdir(root, "p")
      omp.config = vim.deepcopy(original_config)
      omp.setup({ exe = "test-omp.cmd", sessions_dir = root })
      -- Keep the fake timers out of Neovim's event loop and the test runner.
      local mock_uv = setmetatable({}, { __index = uv })
      local mock_vim = setmetatable({ uv = mock_uv }, { __index = vim })
      mock_io = setmetatable({}, { __index = io })
      local env = setmetatable({ vim = mock_vim, io = mock_io }, { __index = _G })
      for _, module in ipairs({ "sidebar", "sessions" }) do
        package.preload["omp_term." .. module] = function()
          return setfenv(assert(loadfile("lua/omp_term/" .. module .. ".lua")), env)()
        end
      end
      mock_uv.hrtime = function()
        return clock * 1e6 + extra_ns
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
        else
          error("unexpected subprocess: " .. vim.inspect(argv))
        end
      end
      package.loaded["omp_term.host"] = {
        list = function()
          return {}
        end,
      }
      vim.g.loaded_omp_term = nil
      vim.cmd("runtime plugin/omp_term.lua")
    end,
    post_case = function()
      vim.cmd("silent! tabonly! | silent! only! | enew!")
      flush()
      for _, module in ipairs({ "sidebar", "sessions" }) do
        local name = "omp_term." .. module
        package.loaded[name], package.preload[name] = nil, nil
      end
      package.loaded["omp_term.focus"] = nil
      package.loaded["omp_term.host"] = host
      vim.notify = notify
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
  eq(sidebar_text():find("History (refreshing", 1, true), nil)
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

T["closes a transcript when a yielded scan loses its visible sidebar"] = function()
  transcript("large", "Large transcript", { string.rep("x", 40000), '{"type":"message"}' })
  local opened, closed, reads = 0, 0, 0
  mock_io.open = function(path, mode)
    local file = assert(io.open(path, mode))
    opened = opened + 1
    return {
      read = function(_, size)
        reads = reads + 1
        extra_ns = extra_ns + 9e6
        return file:read(size)
      end,
      close = function()
        closed = closed + 1
        file:close()
      end,
    }
  end
  vim.cmd.OmpSessions()
  flush()
  finish(leases, lease_ok)
  eq({ opened, closed, reads }, { 1, 0, 1 })
  vim.cmd.tabnew()
  flush()
  advance(1)
  eq({ opened, closed, reads }, { 1, 1, 1 })
end

return T
