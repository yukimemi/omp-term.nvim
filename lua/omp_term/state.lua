--- JSON files kept across editors and reboots.
local M = {}
local uv = vim.uv

---@param name string
---@return string
function M.path(name)
  return vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term", name)
end

--- Replace the file in one step, so another editor never reads half of it.
---@param name string
---@param value table
---@return boolean ok
---@return string? err
function M.write(name, value)
  local path = M.path(name)
  local tmp = path .. "." .. uv.os_getpid()
  local ok, err = pcall(function()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local f = assert(io.open(tmp, "wb"))
    local written, write_err = f:write(vim.json.encode(value))
    local closed, close_err = f:close()
    assert(written, write_err)
    assert(closed, close_err)
    assert(uv.fs_rename(tmp, path))
  end)
  if not ok then
    uv.fs_unlink(tmp)
    return false, tostring(err)
  end
  return true
end

return M
