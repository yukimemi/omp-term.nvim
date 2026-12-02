local M = {}

local console = require("omp_term.console")

--- How many terminal rows from the bottom are searched for the composer.
local TAIL = 60

---@param s string
---@return boolean
local function ascii_edge(s, last)
  local b = last and s:byte(#s) or s:byte(1)
  return b ~= nil and b < 0x80
end

--- The composer is the bottom-most run of rows that start with the rail glyph. Rows that only hold a
--- hint (`ghost_ignore`) count as empty. Wrapped rows are joined with a space only between ASCII words.
---@param lines string[]
---@return string? text
function M.parse(lines)
  local cfg = require("omp_term").config
  local rail = cfg.ghost_rail
  if not rail or rail == "" then
    return nil
  end
  local last = #lines
  while last > 0 and not vim.startswith(lines[last], rail) do
    if #lines - last > TAIL then
      return nil
    end
    last = last - 1
  end
  if last == 0 then
    return nil
  end
  local first = last
  while first > 1 and vim.startswith(lines[first - 1], rail) do
    first = first - 1
  end
  local text = ""
  for i = first, last do
    local row = vim.trim(lines[i]:sub(#rail + 1))
    for _, pat in ipairs(cfg.ghost_ignore) do
      if row:find(pat) then
        row = ""
        break
      end
    end
    if row ~= "" then
      if text ~= "" and ascii_edge(text, true) and ascii_edge(row, false) then
        text = text .. " "
      end
      text = text .. row
    end
  end
  return text ~= "" and text or nil
end

--- The prediction currently shown in the composer of `c`, read off the terminal screen without
--- accepting it. Only meaningful while the composer holds no draft of its own.
---@param c OmpConsole
---@return string?
function M.read(c)
  local lines = vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
  return M.parse(lines)
end

return M
