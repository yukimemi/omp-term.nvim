--- Remember which omp sessions are running, to reopen them after the machine restarts.
local M = {}
local uv = vim.uv
local restoring = false

---@class OmpSavedSession
---@field id string
---@field path string transcript
---@field cwd string
---@field profile string?

local function file()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term", "sessions.json")
end

--- Sessions of this editor's consoles and of every persistent host.
---@return OmpSavedSession[] saved
---@return integer skipped sessions that cannot be reopened
local function collect()
  local sessions = require("omp_term.sessions")
  local items, shown = require("omp_term.console").list(), {}
  for _, c in ipairs(items) do
    if c.host then
      shown[c.host.id] = true
    end
  end
  for _, h in ipairs(require("omp_term.host").list()) do
    if not shown[h.id] then
      items[#items + 1] = h
    end
  end
  local out, seen, skipped = {}, {}, 0
  for _, item in ipairs(items) do
    -- Without a terminal identifier only a console of our own has a PTY to look the session up by.
    local s = (item.terminal_id or item.job) and sessions.active(item)
    -- No id: omp has not written the transcript yet. A Collab guest only holds a copy of somebody's session.
    if not s or not s.id or s.has_messages == false or s.collab_parent then
      skipped = skipped + 1
    elseif not seen[s.id] then
      seen[s.id] = true
      local profile = item.profile or sessions.launch_profile(item.cmd)
      out[#out + 1] = { id = s.id, path = s.path, cwd = s.cwd, profile = profile ~= "default" and profile or nil }
    end
  end
  return out, skipped
end

--- Write the running sessions to disk, replacing the previous list.
function M.save()
  local list, skipped = collect()
  local note = skipped > 0 and (" (%d skipped: no saved conversation, or a Collab guest)"):format(skipped) or ""
  if #list == 0 then
    -- Keep the previous list: saving right after a reboot must not lose what is about to be restored.
    return vim.notify("omp: no running session to save" .. note, vim.log.levels.WARN)
  end
  local path = file()
  local tmp = path .. "." .. uv.os_getpid()
  local ok, err = pcall(function()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(tmp, "wb"))
    local written, write_err = f:write(vim.json.encode(list))
    local closed, close_err = f:close()
    assert(written, write_err)
    assert(closed, close_err)
    assert(uv.fs_rename(tmp, path))
  end)
  if not ok then
    uv.fs_unlink(tmp)
    return vim.notify("omp: cannot save the running sessions: " .. tostring(err), vim.log.levels.ERROR)
  end
  vim.notify(("omp: saved %d running session%s%s"):format(#list, #list == 1 and "" or "s", note))
end

---@return OmpSavedSession[]?
local function load()
  local f = io.open(file(), "rb")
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
    vim.notify("omp: cannot read " .. file(), vim.log.levels.ERROR)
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
  for _, host in ipairs(require("omp_term.host").list()) do
    if not attached[host.id] and matches(host) then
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
  -- Serialize the lease check and launch across editors, including the gap before host registration.
  local acquire = require("omp_term.restore_lock")
  local release, err = acquire(vim.fs.joinpath(vim.fs.dirname(file()), "restore.lock"))
  if not release then
    if err then
      return vim.notify("omp: cannot lock saved sessions: " .. err, vim.log.levels.ERROR)
    end
    return vim.notify("omp: already restoring sessions", vim.log.levels.WARN)
  end
  restoring = true
  local sessions = require("omp_term.sessions")
  local exe = require("omp_term").exe()
  local opened, running, failed = 0, 0, 0
  local win
  local function unlock()
    restoring = false
    release()
  end
  local function finish()
    unlock()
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
          unlock()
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
        local ok, c = pcall(require("omp_term.console").open, cmd, cwd, win)
        if ok and c then
          -- Keep using the same split even if focus moves while waiting for the next lease.
          if not win or not vim.api.nvim_win_is_valid(win) then
            win = vim.fn.win_findbuf(c.buf)[1]
          end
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
