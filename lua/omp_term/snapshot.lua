--- Remember which omp sessions are running, to reopen them after the machine restarts.
local M = {}
local uv = vim.uv
local state = require("omp_term.state")
local FILE = "sessions.json"
local restoring = false
-- Seconds omp may take from its start until it holds the lease of its session.
local STARTUP = 60
-- Milliseconds to wait for the published sessions and their processes, each of which has a shorter timeout.
local IDENTIFY = 20000

---@class OmpSavedSession
---@field id string
---@field path string transcript
---@field cwd string
---@field profile string?

--- Sessions of this editor's consoles and of every persistent host.
---@param items table[] from `sidebar.identify`
---@return OmpSavedSession[] saved
---@return integer skipped sessions that cannot be reopened
local function collect(items)
  local sessions = require("omp_term.sessions")
  local out, seen, skipped = {}, {}, 0
  for _, item in ipairs(items) do
    local c, s = item.console or item.host, item.session
    local profile = c.profile or sessions.launch_profile(c.cmd)
    local id = item.collab and item.collab.sessionId
    if not (s and s.id) and type(id) == "string" and id ~= "" then
      s = sessions.find(id, profile)
    end
    -- No id: omp has not written the transcript yet. A Collab guest only holds a copy of somebody's session.
    if not s or not s.id or s.has_messages == false or s.collab_parent then
      skipped = skipped + 1
    elseif not seen[s.id] then
      seen[s.id] = true
      out[#out + 1] = { id = s.id, path = s.path, cwd = s.cwd, profile = profile ~= "default" and profile or nil }
    end
  end
  return out, skipped
end

--- Write the running sessions to disk, replacing the previous list.
function M.save()
  local items, checked
  require("omp_term.sidebar").identify(function(...)
    items, checked = ...
  end)
  -- Return only once the list is written: what follows is `:qa` or a reboot.
  vim.api.nvim_echo({ { "omp: checking the running sessions..." } }, false, {})
  vim.cmd("redraw")
  vim.wait(IDENTIFY, function()
    return items ~= nil
  end, 20)
  if not items then
    return vim.notify("omp: sessions not saved: could not check which ones are running", vim.log.levels.ERROR)
  end
  local list, skipped = collect(items)
  local note = skipped > 0 and (" (%d skipped: no saved conversation, or a Collab guest)"):format(skipped) or ""
  if #list == 0 then
    -- Keep the previous list: saving right after a reboot must not lose what is about to be restored.
    return vim.notify("omp: no running session to save" .. note, vim.log.levels.WARN)
  end
  local ok, err = state.write(FILE, list)
  if not ok then
    return vim.notify("omp: cannot save the running sessions: " .. err, vim.log.levels.ERROR)
  end
  if not checked then
    note = note .. "; could not check them against the published ones, so some may be wrong"
  end
  vim.notify(
    ("omp: saved %d running session%s%s"):format(#list, #list == 1 and "" or "s", note),
    checked and vim.log.levels.INFO or vim.log.levels.WARN
  )
end

---@return OmpSavedSession[]?
local function load()
  local f = io.open(state.path(FILE), "rb")
  if not f then
    vim.notify("omp: no saved sessions; run :OmpSave first", vim.log.levels.WARN)
    return nil
  end
  local text = f:read("*a")
  f:close()
  local ok, list = pcall(vim.json.decode, text)
  ok = ok and vim.islist(list)
  for _, s in ipairs(ok and list or {}) do
    ok = ok
      and type(s) == "table"
      and type(s.id) == "string"
      and type(s.path) == "string"
      and type(s.cwd) == "string"
      and (s.profile == nil or type(s.profile) == "string")
  end
  if not ok then
    vim.notify("omp: cannot read " .. state.path(FILE), vim.log.levels.ERROR)
    return nil
  end
  return list
end

--- omp takes its lease after starting. Until it writes a breadcrumb, check the launch arguments
--- of both local consoles and registered hosts, including hosts attached to another editor.
local function running_session(saved)
  local sessions = require("omp_term.sessions")
  local key = sessions.path_key(saved.path)
  local function matches(item)
    local active = (item.terminal_id or item.job) and sessions.active(item)
    if active then
      return active.id == saved.id or sessions.path_key(active.path) == key
    end
    for i, arg in ipairs(item.cmd) do
      if arg == "--" then
        break
      end
      if arg == "--resume" or arg == "--restore" then
        local path = item.cmd[i + 1]
        return path ~= nil and sessions.path_key(path) == key
      end
    end
    return false
  end
  local attached = {}
  for _, c in ipairs(require("omp_term.console").list()) do
    if matches(c) then
      return true
    end
    if c.host then
      attached[c.host.id] = true
    end
  end
  -- Past its startup a host is running only if the lease says so: a registration left behind by a reboot looks
  -- alive once another process gets its PID.
  local recent = os.time() - STARTUP
  for _, host in ipairs(require("omp_term.host").list()) do
    if not attached[host.id] and (host.started or 0) >= recent and matches(host) then
      return true
    end
  end
  return false
end

--- Reopen the saved sessions in one window, the last one showing, and leave alone those still running.
---@param continue boolean? also continue the turn each session was in when it stopped
function M.restore(continue)
  if restoring then
    return vim.notify("omp: already restoring sessions", vim.log.levels.WARN)
  end
  local list = load()
  if not list then
    return
  end
  restoring = true
  local sessions = require("omp_term.sessions")
  local exe = require("omp_term").exe()
  local opened, running, failed = 0, 0, 0
  local win, last_buf
  local function finish()
    restoring = false
    local parts = { ("omp: reopened %d of %d sessions"):format(opened, #list) }
    if running > 0 then
      parts[#parts + 1] = running .. " still running"
    end
    if failed > 0 then
      parts[#parts + 1] = failed
        .. " could not be reopened (transcript missing or invalid, owner unknown, or omp did not start)"
    end
    vim.notify(table.concat(parts, ", "), failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
  end

  local function restore_next(i)
    local s = list[i]
    if not s then
      return finish()
    end
    -- Opening a console can wait for a persistent host. Check ownership only after the previous open returns.
    sessions.lease({ s.id }, function(held, unknown)
      if not held then
        if i == 1 then
          restoring = false
          return vim.notify("omp: could not check which sessions are running; not restoring", vim.log.levels.ERROR)
        end
        failed = failed + #list - i + 1
        return finish()
      end
      if sessions.transcript_id(s.path) ~= s.id then
        failed = failed + 1
      elseif held[s.id] or running_session(s) then
        running = running + 1
      elseif unknown[s.id] then
        failed = failed + 1
      else
        local cmd = { exe, continue and "--restore" or "--resume", s.path }
        if s.profile or sessions.launch_profile(cmd) ~= "default" then
          vim.list_extend(cmd, { "--profile", s.profile or "default" })
        end
        local stat = uv.fs_stat(s.cwd)
        local cwd = stat and stat.type == "directory" and s.cwd or nil
        -- Keep using the same split even if focus moves while waiting for the next lease, unless the user has
        -- opened something else in it.
        if win and not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == last_buf) then
          win = nil
        end
        local ok, c = pcall(require("omp_term.console").open, cmd, cwd, win)
        if ok and c then
          win, last_buf = vim.fn.win_findbuf(c.buf)[1], c.buf
          opened = opened + 1
        else
          failed = failed + 1
          if not ok then
            vim.notify("omp: cannot reopen " .. s.path .. ": " .. tostring(c), vim.log.levels.ERROR)
          end
        end
      end
      restore_next(i + 1)
    end)
  end
  restore_next(1)
end

return M
