--- The user's own marks and notes on sessions, shared by every editor on this machine.
local M = {}
local uv = vim.uv
local state = require("omp_term.state")
local NAME = "notes.json"
local notes, stamp

---@class OmpNote
---@field mark boolean?
---@field text string?

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  local ok, result = pcall(vim.json.decode, data)
  if not ok or type(result) ~= "table" then
    return nil
  end
  for _, note in pairs(result) do
    if type(note) ~= "table" or (note.text ~= nil and type(note.text) ~= "string") then
      return nil
    end
  end
  return result
end

--- Every note by session, read again only when the file changed.
---@return table<string, OmpNote>? notes nil if the file cannot be read
function M.all()
  local path = state.path(NAME)
  local stat, _, code = uv.fs_stat(path)
  if code == "ENOENT" then
    notes, stamp = {}, nil
    return notes
  end
  local current = stat and table.concat({ stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino }, ":") or code
  if not notes or current ~= stamp then
    notes = stat and read(path)
    if not notes and current ~= stamp then
      vim.notify("omp: cannot read " .. path, vim.log.levels.ERROR)
    end
    stamp = current
  end
  return notes or nil
end

-- Deliberately without a lock: this runs only on a key press and never yields between reading the current file and
-- replacing it. Two editors would have to receive their keys within the same few milliseconds.
local function update(id, change)
  local all = M.all()
  if not all then
    -- Writing would lose the notes that could not be read.
    return vim.notify("omp: note not saved: cannot read " .. state.path(NAME), vim.log.levels.ERROR)
  end
  local changed = vim.deepcopy(all)
  local note = changed[id] or {}
  change(note)
  changed[id] = next(note) and note or nil
  local ok, err = state.write(NAME, changed)
  if not ok then
    vim.notify("omp: note not saved: " .. err, vim.log.levels.ERROR)
  end
end

---@param id string
function M.toggle_mark(id)
  update(id, function(note)
    note.mark = not note.mark or nil
  end)
end

---@param id string
---@param text string an empty text removes the note
function M.set_text(id, text)
  update(id, function(note)
    note.text = text ~= "" and text or nil
  end)
end

return M
