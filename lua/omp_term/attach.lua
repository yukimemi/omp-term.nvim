local M = {}

---@param args string[]
---@param cb fun(res: vim.SystemCompleted)
local function run(args, cb)
  local ok, err = pcall(vim.system, args, { text = true, timeout = 15000 }, function(res)
    vim.schedule(function()
      cb(res)
    end)
  end)
  if not ok then
    vim.notify("omp: " .. tostring(err), vim.log.levels.ERROR)
  end
end

---@param res vim.SystemCompleted
---@return table?
local function decode(res)
  if res.code ~= 0 then
    vim.notify("omp: " .. vim.trim(res.stderr ~= "" and res.stderr or res.stdout), vim.log.levels.ERROR)
    return nil
  end
  local ok, data = pcall(vim.json.decode, res.stdout)
  if not ok then
    vim.notify("omp: unexpected output: " .. res.stdout, vim.log.levels.ERROR)
    return nil
  end
  return data
end

function M.hosts(data)
  local hosts = {}
  if type(data) == "table" and type(data.hosts) == "table" then
    for _, h in ipairs(data.hosts) do
      if type(h) == "table" and type(h.instanceId) == "string" and type(h.cwd) == "string" then
        hosts[#hosts + 1] = h
      end
    end
  end
  return hosts
end

function M.descendant(pid, root)
  local seen = {}
  while pid > 0 and not seen[pid] do
    if pid == root then
      return true
    end
    seen[pid] = true
    local ok, proc = pcall(vim.api.nvim_get_proc, pid)
    if not ok or type(proc) ~= "table" or type(proc.ppid) ~= "number" then
      return nil
    end
    pid = proc.ppid
  end
  return false
end

--- A wrapper or legacy Neovim host may own omp as a descendant. A session ID alone is not a process identity.
function M.find_host(hosts, pid, session_id, descendant)
  if not pid then
    return nil
  end
  local exact, candidate
  for _, h in ipairs(hosts) do
    if h.pid == pid then
      if exact then
        return nil
      end
      exact = h
    end
    if type(session_id) == "string" and session_id ~= "" and h.sessionId == session_id then
      candidate = candidate == nil and h or false
    end
  end
  if exact then
    return exact
  end
  if type(session_id) ~= "string" or session_id == "" then
    for _, h in ipairs(hosts) do
      if type(h.pid) == "number" and (descendant or M.descendant)(h.pid, pid) then
        if candidate then
          return nil
        end
        candidate = h
      end
    end
    return candidate
  end
  if candidate and type(candidate.pid) == "number" and (descendant or M.descendant)(candidate.pid, pid) then
    return candidate
  end
end

---@param h table
---@return string
local function format(h)
  local state = h.busy and "working" or "idle"
  local name = h.sessionName or h.sessionId
  local model = h.model and h.model.id or "?"
  return ("[%s] %s  (%s)  %s"):format(state, name, model, h.cwd)
end

--- A terminal starts before the join handshake. The active replica appears only after receiving the host's snapshot.
local function await_replica(console, c, parent, on_ready)
  local items = { { key = c.buf, console = c } }
  local reading, dirty, done
  local function probe()
    reading, dirty = true, false
    require("omp_term.sessions").resolve_active(items, function(result)
      reading = false
      local session = result and result[c.buf]
      if not result then
        done = true
      elseif session and session.collab_parent and (not parent or parent == "" or session.collab_parent == parent) then
        done = true
        on_ready(c)
      elseif dirty then
        probe()
      end
    end, function()
      return console.get(c.buf) == c and vim.api.nvim_buf_is_valid(c.buf)
    end)
  end
  local function changed()
    if done then
      return true
    end
    dirty = true
    if not reading then
      probe()
    end
  end
  vim.api.nvim_buf_attach(c.buf, false, { on_lines = changed })
  changed()
end

--- Join a specific published host, requesting only the access it offers.
---@param on_ready? fun(c: OmpConsole) called after the guest loads the host's snapshot
function M.join(h, on_ready)
  local exe = require("omp_term").exe()
  local args = { exe, "collab", "link", h.instanceId, "--json" }
  if h.access == "view" then
    table.insert(args, "--view")
  end
  run(args, function(r)
    local link = decode(r)
    if link and link.url then
      local console = require("omp_term.console")
      local c = console.open({ exe, "join", link.url })
      if c and on_ready then
        await_replica(console, c, h.sessionId, on_ready)
      end
    end
  end)
end

--- Older persistent hosts cannot relay terminal output. Join the same running process through Collab instead.
---@param on_ready? fun(c: OmpConsole) called after the guest loads the host's snapshot
function M.join_host(host, on_ready)
  local exe = require("omp_term").exe()
  run({ exe, "collab", "list", "--json" }, function(res)
    local data = decode(res)
    if not data then
      return
    end
    local ok, session = pcall(require("omp_term.sessions").active, {
      cmd = host.cmd,
      terminal_id = host.terminal_id,
    })
    local h = M.find_host(M.hosts(data), host.omp_pid or host.pid, ok and session and session.id)
    if h then
      M.join(h, on_ready)
    else
      vim.notify(
        "omp: this host uses an older terminal protocol and no matching Collab session is published",
        vim.log.levels.WARN
      )
    end
  end)
end

--- Pick a live omp session from `omp collab list` and join it in a console.
function M.attach()
  local exe = require("omp_term").exe()
  run({ exe, "collab", "list", "--json" }, function(res)
    local data = decode(res)
    if not data then
      return
    end
    local hosts = M.hosts(data)
    if #hosts == 0 then
      return vim.notify(
        "omp: no sessions are published. Run /collab in omp, or `omp config set collab.autoStart control`.",
        vim.log.levels.WARN
      )
    end
    vim.ui.select(hosts, { prompt = "Attach to omp session", format_item = format }, function(h)
      if not h then
        return
      end
      M.join(h)
    end)
  end)
end

return M
