--- The user's own marks and notes on sessions, shared by every editor on this machine.
local M = {}
local uv = vim.uv
local state = require("omp_term.state")
local DIR = "notes"

local function name(id, extension)
  return DIR .. "/" .. vim.fn.sha256(id) .. extension
end

local function read_text(path)
  local fd, open_err, code = uv.fs_open(path, "r", 0)
  if not fd then
    if code ~= "ENOENT" then
      return nil, open_err
    end
    return nil
  end
  local stat = uv.fs_fstat(fd)
  local data = stat and uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  local ok, note = pcall(vim.json.decode, data)
  if ok and type(note) == "table" and type(note.text) == "string" then
    return note.text
  end
  return nil, "cannot read " .. path
end

---@class OmpNote
---@field mark boolean?
---@field text string?

local function no_note() end

--- Read annotations once per redraw, then look up rows without touching the filesystem.
---@return fun(id: string?): OmpNote?
function M.reader()
  local dir = state.path(DIR)
  local scan, err, code = uv.fs_scandir(dir)
  if not scan then
    if code ~= "ENOENT" then
      vim.notify_once("omp: " .. err, vim.log.levels.ERROR)
    end
    return no_note
  end
  local notes = {}
  while true do
    local filename = uv.fs_scandir_next(scan)
    if not filename then
      break
    end
    local key, extension = filename:match("^(%x+)%.(%a+)$")
    if extension == "mark" then
      notes[key] = notes[key] or {}
      notes[key].mark = true
    elseif extension == "json" then
      local text, read_err = read_text(vim.fs.joinpath(dir, filename))
      if text then
        notes[key] = notes[key] or {}
        notes[key].text = text
      elseif read_err then
        vim.notify_once("omp: " .. read_err, vim.log.levels.ERROR)
      end
    end
  end
  if not next(notes) then
    return no_note
  end
  return function(id)
    return id and notes[vim.fn.sha256(id)]
  end
end

local function save_error(err)
  vim.notify("omp: note not saved: " .. err, vim.log.levels.ERROR)
end

---@param id string
function M.toggle_mark(id)
  local path = state.path(name(id, ".mark"))
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  -- The empty directory is the mark itself. If another toggle creates it first, retry the removal.
  while true do
    local removed, remove_err, remove_code = uv.fs_rmdir(path)
    if removed then
      return
    elseif remove_code ~= "ENOENT" then
      return save_error(remove_err)
    end
    local created, create_err, create_code = uv.fs_mkdir(path, 448)
    if created then
      return
    elseif create_code ~= "EEXIST" then
      return save_error(create_err)
    end
  end
end

---@param id string
---@param text string an empty text removes the note
function M.set_text(id, text)
  local file = name(id, ".json")
  local path = state.path(file)
  local _, read_err = read_text(path)
  if read_err then
    return save_error(read_err)
  end

  if text == "" then
    local removed, err, code = uv.fs_unlink(path)
    if not removed and code ~= "ENOENT" then
      save_error(err)
    end
  else
    local ok, err = state.write(file, { text = text })
    if not ok then
      save_error(err)
    end
  end
end

return M
