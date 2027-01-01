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
      out[#out + 1] = { id = s.id, path = s.path, cwd = s.cwd, profile = sessions.profile(item) }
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

--- Whether a console of this editor shows `path`. omp takes its lease only some time after it starts, and a
--- console that has just been told to resume `path` has no breadcrumb either.
local function shown(path)
  local sessions = require("omp_term.sessions")
  local key = sessions.path_key(path)
  for _, c in ipairs(require("omp_term.console").list()) do
    local s = sessions.active(c)
    if s and sessions.path_key(s.path) == key or not s and vim.tbl_contains(c.cmd, path) then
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
  local lease = require("omp_term.sessions").lease
  local exe = require("omp_term").exe()
  local opened, running, failed = 0, 0, 0
  local win
  local function finish()
    restoring = false
    local parts = { ("omp: reopened %d of %d sessions"):format(opened, #list) }
    if running > 0 then
      parts[#parts + 1] = running .. " still running"
    end
    if failed > 0 then
      parts[#parts + 1] = failed .. " could not be reopened (transcript missing, owner unknown, or omp did not start)"
    end
    vim.notify(table.concat(parts, ", "), failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
  end

  local function restore_next(i)
    local s = list[i]
    if not s then
      return finish()
    end
    -- Opening a console can wait for a persistent host. Check ownership only after the previous open returns.
    lease({ s.id }, function(held, unknown)
      if not held then
        if i == 1 then
          restoring = false
          return vim.notify("omp: could not check which sessions are running; not restoring", vim.log.levels.ERROR)
        end
        failed = failed + #list - i + 1
        return finish()
      end
      if held[s.id] or shown(s.path) then
        running = running + 1
      elseif unknown[s.id] or not uv.fs_stat(s.path) then
        failed = failed + 1
      else
        local cmd = { exe, continue and "--restore" or "--resume", s.path }
        if s.profile then
          vim.list_extend(cmd, { "--profile", s.profile })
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
