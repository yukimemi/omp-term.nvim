local test = require("mini.test")
local eq = test.expect.equality
local child = test.new_child_neovim()
local root, host

--- A fresh editor sharing only the files on disk with the previous one, like after a reboot.
local function boot()
  child.restart()
  child.lua(
    [[
    local repo, root = ...
    vim.opt.runtimepath:prepend(repo)
    vim.env.XDG_STATE_HOME = vim.fs.joinpath(root, "state")
    vim.env.PI_CODING_AGENT_DIR = vim.fs.joinpath(root, "agent")
    vim.env.PI_CONFIG_DIR = nil
    vim.env.OMP_PROFILE = nil
    vim.env.PI_PROFILE = nil
    vim.cmd("runtime plugin/omp_term.lua")
    -- The default opener splits, so a split per restored session would show.
    require("omp_term").setup({ exe = "test-omp", checktime = false })

    _G.started, _G.notes, _G.held, _G.unknown, _G.published, _G.broken = {}, {}, {}, {}, {}, nil
    vim.notify = function(message)
      notes[#notes + 1] = message
    end
    local system, jobstart = vim.system, vim.fn.jobstart
    vim.system = function(argv, opts, callback)
      if ancestry_fails and vim.fs.basename(argv[#argv]) == "ancestry_worker.lua" then
        return callback({ code = 1 })
      end
      if argv[1] ~= "test-omp" then
        return system(argv, opts, callback)
      end
      if argv[2] == "collab" then
        return callback({ code = collab_fails and 1 or 0, stdout = vim.json.encode({ hosts = published }) })
      end
      local ids = vim.list_slice(argv, 6)
      local function requested(id)
        return vim.tbl_contains(ids, id)
      end
      callback({
        code = lease_fails and 1 or 0,
        stdout = vim.json.encode({ held = vim.tbl_filter(requested, held), unknown = vim.tbl_filter(requested, unknown) }),
      })
    end
    vim.fn.jobstart = function(cmd, opts)
      started[#started + 1] = { cmd = cmd, cwd = vim.fs.normalize(opts.cwd) }
      if broken and vim.tbl_contains(cmd, broken) then
        error("cannot start")
      end
      return jobstart({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE" }, opts)
    end

    -- Start a console and leave the breadcrumb omp would write for it.
    function _G.run(path, args, agent)
      local c = assert(require("omp_term").open(args or {}, true))
      local id = c.terminal_id or vim.api.nvim_get_chan_info(c.job).pty:sub(6):gsub("/", "-")
      local dir = vim.fs.joinpath(agent or vim.env.PI_CODING_AGENT_DIR, "terminal-sessions")
      vim.fn.mkdir(dir, "p")
      local file = vim.fs.joinpath(dir, id)
      vim.fn.writefile({ root, path }, file)
      -- Linux stamps files with a coarse clock, which can read a few milliseconds before the console's start.
      local after = os.time() + 1
      assert(vim.uv.fs_utime(file, after, after))
    end
  ]],
    { vim.uv.cwd(), root }
  )
end

local function transcript(id, header)
  local cwd = vim.fs.joinpath(root, "cwd-" .. id)
  vim.fn.mkdir(cwd, "p")
  local dir = vim.fs.joinpath(root, header and "collab" or "sessions")
  vim.fn.mkdir(dir, "p")
  local path = vim.fs.joinpath(dir, "date_" .. id .. ".jsonl")
  local first = vim.tbl_extend("force", { type = "session", id = id, cwd = cwd }, header or {})
  vim.fn.writefile({ vim.json.encode(first), '{"type":"message"}' }, path)
  return path, cwd
end

local function run(path, args)
  child.lua("run(...)", { path, args })
end

local function notes()
  return child.lua_get("table.concat(notes, '\\n')")
end

local function restore(command)
  child.lua("started, notes = {}, {}")
  child.cmd(command or "OmpRestore")
  assert(vim.wait(2000, function()
    return child.lua_get("#notes") > 0 and child.lua_get("notes[#notes]:find('omp: ') ~= nil")
  end, 10))
  return child.lua_get("started")
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      -- Keep the socket path below the Unix-domain socket limit, including on macOS.
      root = vim.fn.has("win32") == 1 and vim.fs.normalize(vim.fn.tempname())
        or assert(vim.uv.fs_mkdtemp("/tmp/omp-XXXXXX"))
      vim.fn.mkdir(root, "p")
      host = nil
      boot()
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
      vim.fn.delete(root, "rf")
    end,
  },
})

T["reopens every saved session in one window after a restart"] = function()
  local a, a_cwd = transcript("a")
  local b, b_cwd = transcript("b")
  local c, c_cwd = transcript("c")
  run(a)
  run(b)
  run(c)
  child.cmd("OmpSave")
  eq(notes(), "omp: saved 3 running sessions")

  boot()
  local started = restore()
  eq(started, {
    { cmd = { "test-omp", "--resume", a }, cwd = a_cwd },
    { cmd = { "test-omp", "--resume", b }, cwd = b_cwd },
    { cmd = { "test-omp", "--resume", c }, cwd = c_cwd },
  })
  eq(notes(), "omp: reopened 3 of 3 sessions")
  eq(#child.api.nvim_list_wins(), 2)
  eq(child.lua_get([[#require("omp_term.console").list()]]), 3)
  eq(child.lua_get([[require("omp_term.console").list()[3].buf]]), child.api.nvim_get_current_buf())

  boot()
  eq(restore("OmpRestore!")[1].cmd, { "test-omp", "--restore", a })
end

T["saves the session a console runs instead of one started inside it"] = function()
  local nested = transcript("nested")
  local own, own_cwd = transcript("own")
  local project = vim.fs.joinpath(root, "agent", "sessions", "project")
  vim.fn.mkdir(project, "p")
  local stored = vim.fs.joinpath(project, vim.fs.basename(own))
  assert(vim.uv.fs_rename(own, stored))
  run(nested)
  -- A guest of the same session, which the sidebar lists in its place.
  run((transcript("guest", { forkTrigger = "collab", parentSession = "own" })))
  child.lua([[
    function _G.publish(id)
      local pid = vim.fn.jobpid(require("omp_term.console").list()[1].job)
      published = {
        { instanceId = "one", cwd = "", sessionId = id, pid = pid },
        { instanceId = "two", cwd = "", sessionId = "nested", pid = vim.fn.getpid() },
      }
    end
    publish("own")
  ]])
  child.cmd("OmpSave")
  assert(notes():find("^omp: saved 1 running session %(1 skipped"), notes())

  -- A session without a transcript to reopen is not replaced by the nested one either.
  child.lua("notes = {}; publish('unsaved')")
  child.cmd("OmpSave")
  assert(notes():find("no running session to save", 1, true), notes())

  boot()
  eq(restore(), { { cmd = { "test-omp", "--resume", stored }, cwd = own_cwd } })
end

T["says when the saved sessions could not be checked, and keeps the list when nothing answers"] = function()
  local a = transcript("a")
  run(a)
  child.lua("collab_fails = true")
  child.cmd("OmpSave")
  assert(notes():find("^omp: saved 1 running session; could not check"), notes())

  -- The published session may be the one of the first console, even though a guest of it is open as well.
  run((transcript("guest", { forkTrigger = "collab", parentSession = "own" })))
  child.lua([[
    notes, collab_fails, ancestry_fails = {}, false, true
    published = { { instanceId = "one", cwd = "", sessionId = "own", pid = vim.fn.getpid() } }
  ]])
  child.cmd("OmpSave")
  assert(notes():find("^omp: saved 1 running session %(1 skipped.*%); could not check"), notes())

  run((transcript("b")))
  child.lua("notes = {}; vim.wait = function() return false, -1 end")
  child.cmd("OmpSave")
  assert(notes():find("sessions not saved", 1, true), notes())

  boot()
  local started = restore()
  eq(#started, 1)
  eq(started[1].cmd, { "test-omp", "--resume", a })
end

T["leaves running sessions alone and reports missing transcripts"] = function()
  local a = transcript("a")
  local b = transcript("b")
  local c = transcript("c")
  local d = transcript("d")
  for _, path in ipairs({ a, b, c, d }) do
    run(path)
  end
  child.cmd("OmpSave")
  boot()
  vim.fn.delete(b)
  child.lua("held, unknown = { 'a' }, { 'c' }")
  local started = restore()
  eq(#started, 1)
  eq(started[1].cmd, { "test-omp", "--resume", d })
  assert(notes():find("reopened 1 of 4 sessions, 1 still running, 2 could not", 1, true), notes())

  boot()
  child.lua("lease_fails = true")
  eq(restore(), {})
  assert(notes():find("not restoring", 1, true), notes())
end

T["skips a session claimed while the previous console opens"] = function()
  local a, a_cwd = transcript("a")
  local b = transcript("b")
  local c, c_cwd = transcript("c")
  run(a)
  run(b)
  run(c)
  child.cmd("OmpSave")
  boot()
  child.lua(
    [[
    local first = ...
    local console = require("omp_term.console")
    local open = console.open
    console.open = function(cmd, cwd, win)
      local result = open(cmd, cwd, win)
      if cmd[3] == first then
        held = { "b" }
      end
      return result
    end
  ]],
    { a }
  )

  eq(restore(), {
    { cmd = { "test-omp", "--resume", a }, cwd = a_cwd },
    { cmd = { "test-omp", "--resume", c }, cwd = c_cwd },
  })
  eq(notes(), "omp: reopened 2 of 3 sessions, 1 still running")
  eq(#child.api.nvim_list_wins(), 2)
end

T["keeps the restore split when focus moves during a lease check"] = function()
  run((transcript("a")))
  run((transcript("b")))
  child.cmd("OmpSave")
  boot()
  local edit_win = child.api.nvim_get_current_win()
  local edit_buf = child.api.nvim_get_current_buf()
  child.lua([[
    local system = vim.system
    vim.system = function(argv, opts, callback)
      if argv[1] == "test-omp" and argv[6] == "b" then
        _G.reply_to_lease = function()
          system(argv, opts, callback)
        end
      else
        return system(argv, opts, callback)
      end
    end
  ]])

  child.cmd("OmpRestore")
  assert(vim.wait(2000, function()
    return child.lua_get("reply_to_lease ~= nil")
  end, 10))
  local restore_win = child.api.nvim_get_current_win()
  child.api.nvim_set_current_win(edit_win)
  child.lua("reply_to_lease()")
  assert(vim.wait(2000, function()
    return notes() == "omp: reopened 2 of 2 sessions"
  end, 10))

  eq(#child.api.nvim_list_wins(), 2)
  eq(child.api.nvim_get_current_win(), edit_win)
  eq(child.api.nvim_win_get_buf(edit_win), edit_buf)
  eq(child.api.nvim_win_get_buf(restore_win), child.lua_get([[require("omp_term.console").list()[2].buf]]))
end

T["does not replace a file opened in the restore split"] = function()
  run((transcript("a")))
  run((transcript("b")))
  child.cmd("OmpSave")
  boot()
  child.lua([[
    local system = vim.system
    vim.system = function(argv, opts, callback)
      if argv[1] == "test-omp" and argv[6] == "b" then
        vim.cmd("enew")
        _G.edited = { win = vim.api.nvim_get_current_win(), buf = vim.api.nvim_get_current_buf() }
      end
      return system(argv, opts, callback)
    end
  ]])
  eq(#restore(), 2)
  local edited = child.lua_get("edited")
  eq(child.api.nvim_win_get_buf(edited.win), edited.buf)
  eq(#child.api.nvim_list_wins(), 3)
end

T["a session that does not start keeps the window of the previous one"] = function()
  local a = transcript("a")
  local b = transcript("b")
  run(a)
  run(b)
  child.cmd("OmpSave")
  boot()
  child.lua("broken = ...", { b })
  eq(#restore(), 2)
  eq(#child.api.nvim_list_wins(), 2)
  eq(child.lua_get([[require("omp_term.console").list()[1].buf]]), child.api.nvim_get_current_buf())
end

T["skips what cannot be resumed and never replaces the list with an empty one"] = function()
  child.cmd("OmpRestore")
  assert(notes():find("no saved sessions", 1, true), notes())
  child.lua("notes = {}")

  local a = transcript("a")
  run(a)
  run(vim.fs.joinpath(root, "sessions", "not-written-yet.jsonl"))
  run((transcript("guest", { forkTrigger = "collab", parentSession = "host" })))
  child.cmd("OmpSave")
  assert(notes():find("saved 1 running session (2 skipped", 1, true), notes())

  boot()
  child.cmd("OmpSave")
  assert(notes():find("no running session to save", 1, true), notes())
  eq(restore()[1].cmd, { "test-omp", "--resume", a })
end

T["does not reopen a session whose omp has not taken ownership yet"] = function()
  local a = transcript("a")
  run(a)
  child.cmd("OmpSave")
  boot()
  eq(#restore(), 1)
  eq(restore(), {})
  eq(notes(), "omp: reopened 0 of 1 sessions, 1 still running")

  -- omp writes its breadcrumb before it takes the lease.
  boot()
  run(a)
  eq(restore(), {})
  eq(notes(), "omp: reopened 0 of 1 sessions, 1 still running")
end

T["does not reopen sessions whose registered hosts are starting without a local console"] = function()
  local a = transcript("a")
  run(a)
  child.cmd("OmpSave")
  boot()
  child.lua(
    [[
    local path = ...
    local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term", "hosts")
    vim.fn.mkdir(dir, "p")
    function _G.register_host(flag, age)
      local started = os.time() - age
      local info = { id = "starting", pid = vim.fn.getpid(), started = started, cmd = { "test-omp", flag, path } }
      vim.fn.writefile({ vim.json.encode(info) }, vim.fs.joinpath(dir, "starting.json"))
    end
  ]],
    { a }
  )
  for _, flag in ipairs({ "--resume", "--restore" }) do
    child.lua("register_host(...)", { flag, 0 })
    eq(restore(), {})
    eq(notes(), "omp: reopened 0 of 1 sessions, 1 still running")
  end
  -- Left behind by a reboot, with its PID now belonging to another process.
  child.lua("register_host(...)", { "--resume", 3600 })
  eq(restore()[1].cmd, { "test-omp", "--resume", a })
end

T["does not start a transcript under another session's lease result"] = function()
  local a, cwd = transcript("a")
  local b, b_cwd = transcript("b")
  child.lua(
    [[
    local a, cwd, b, b_cwd = ...
    local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term")
    vim.fn.mkdir(dir, "p")
    vim.fn.writefile({ vim.json.encode({
      { id = "unowned", path = a, cwd = cwd },
      { id = "b", path = b, cwd = b_cwd },
    }) }, vim.fs.joinpath(dir, "sessions.json"))
    held = { "a" }
  ]],
    { a, cwd, b, b_cwd }
  )

  eq(restore(), { { cmd = { "test-omp", "--resume", b }, cwd = b_cwd } })
  assert(notes():find("reopened 1 of 2 sessions, 1 could not be reopened", 1, true), notes())
end

T["keeps the list when the only session has no conversation"] = function()
  local a = transcript("a")
  run(a)
  child.cmd("OmpSave")
  boot()
  local empty = transcript("empty")
  vim.fn.writefile({ vim.fn.readfile(empty)[1] }, empty)
  run(empty)
  child.cmd("OmpSave")
  assert(notes():find("no running session to save", 1, true), notes())
  eq(restore()[1].cmd, { "test-omp", "--resume", a })
end

T["recovers once a malformed list is replaced"] = function()
  run((transcript("a")))
  child.cmd("OmpSave")
  local file = child.lua_get([[vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term", "sessions.json")]])
  local saved = vim.fn.readfile(file)
  boot()
  for _, text in ipairs({ "[42]", '[{"id":"a"}]', '{"id":"a"}', "{" }) do
    vim.fn.writefile({ text }, file)
    eq(restore(), {})
    assert(notes():find("cannot read", 1, true), notes())
  end
  vim.fn.writefile(saved, file)
  eq(#restore(), 1)
end

T["remembers a profile chosen through the environment"] = function()
  local home = vim.fs.joinpath(root, "home")
  child.lua(
    [[
    local home, path = ...
    vim.uv.os_homedir = function() return home end
    vim.env.OMP_PROFILE = "work"
    run(path, {}, vim.fs.joinpath(home, ".omp", "profiles", "work", "agent"))
    vim.env.OMP_PROFILE = "other"
  ]],
    { home, (transcript("a")) }
  )
  child.cmd("OmpSave")
  boot()
  local cmd = restore()[1].cmd
  eq({ cmd[4], cmd[5] }, { "--profile", "work" })
end

T["saves the host's launch profile from a different editor"] = function()
  local a, cwd = transcript("a")
  local home = vim.fs.joinpath(root, "home")
  host = child.lua(
    [[
    vim.env.OMP_PROFILE = "work"
    local env, terminal_id = require("omp_term.sessions").terminal_env()
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE" }
    return assert(require("omp_term.host").spawn(cmd, ..., env, terminal_id, { 80, 24 }))
  ]],
    { cwd }
  )
  local dir = vim.fs.joinpath(home, ".omp", "profiles", "work", "agent", "terminal-sessions")
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ cwd, a }, vim.fs.joinpath(dir, host.terminal_id))

  boot()
  child.lua(
    [[
    local home = ...
    vim.uv.os_homedir = function() return home end
  ]],
    { home }
  )
  child.cmd("OmpSave")
  eq(notes(), "omp: saved 1 running session")
  eq(restore(), {})
  eq(notes(), "omp: reopened 0 of 1 sessions, 1 still running")
end

T["keeps the default profile after the environment starts selecting a named profile"] = function()
  local a = transcript("a")
  run(a)
  child.lua([[vim.env.OMP_PROFILE = "other"]])
  child.cmd("OmpSave")
  eq(notes(), "omp: saved 1 running session")

  boot()
  child.lua([[vim.env.OMP_PROFILE = "other"]])
  eq(restore()[1].cmd, { "test-omp", "--resume", a, "--profile", "default" })
end

T["reopens a session under the profile it was started with"] = function()
  local a = transcript("a")
  local home = vim.fs.joinpath(root, "home")
  -- Profiles live below the home directory, wherever PI_CODING_AGENT_DIR points.
  child.lua(
    [[
    local home, path = ...
    vim.uv.os_homedir = function() return home end
    run(path, { "--profile=work" }, vim.fs.joinpath(home, ".omp", "profiles", "work", "agent"))
  ]],
    { home, a }
  )
  child.cmd("OmpSave")
  boot()
  eq(restore()[1].cmd, { "test-omp", "--resume", a, "--profile", "work" })
end

return T
