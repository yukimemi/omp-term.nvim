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

---@param h table
---@return string
local function format(h)
  local state = h.busy and "working" or "idle"
  local name = h.sessionName or h.sessionId
  local model = h.model and h.model.id or "?"
  return ("[%s] %s  (%s)  %s"):format(state, name, model, h.cwd)
end

--- Join a specific published host, requesting only the access it offers.
function M.join(h)
  local exe = require("omp_term").exe()
  local args = { exe, "collab", "link", h.instanceId, "--json" }
  if h.access == "view" then
    table.insert(args, "--view")
  end
  run(args, function(r)
    local link = decode(r)
    if link and link.url then
      require("omp_term.console").open({ exe, "join", link.url })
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
    local hosts = data.hosts or {}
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
