local M = {}

local console = require("omp_term.console")

---@param pb integer
---@return string
local function text_of(pb)
  local text = table.concat(vim.api.nvim_buf_get_lines(pb, 0, -1, false), "\n")
  return (text:gsub("%s+$", ""))
end

---@param pb integer
local function clear(pb)
  vim.api.nvim_buf_set_lines(pb, 0, -1, false, {})
end

---@param pb integer
---@return OmpConsole?
local function owner(pb)
  return console.get(vim.b[pb].omp_console)
end

local function submit(pb)
  local c = owner(pb)
  local text = text_of(pb)
  if not c or text == "" then
    return
  end
  console.submit(c, text)
  clear(pb)
end

--- Move the draft into omp's composer (not submitted), then press omp's clipboard-paste key.
--- The draft goes first so the image chip lands after the text typed before it.
local function paste_image(pb)
  local c = owner(pb)
  if not c then
    return
  end
  console.paste(c, text_of(pb))
  clear(pb)
  console.send(c, "\22")
end

---@param pb integer
local function set_keymaps(pb)
  local cfg = require("omp_term").config
  if not cfg.keymaps then
    return
  end
  local function map(modes, lhs, rhs, desc)
    vim.keymap.set(modes, lhs, rhs, { buffer = pb, desc = desc })
  end
  map("n", "<CR>", function()
    submit(pb)
  end, "omp: submit")
  map("i", "<C-s>", function()
    submit(pb)
  end, "omp: submit")
  map({ "n", "i" }, "<C-v>", function()
    paste_image(pb)
  end, "omp: paste clipboard (image first)")
  map({ "n", "i" }, "<M-v>", function()
    paste_image(pb)
  end, "omp: paste clipboard (image first)")
  map({ "n", "i" }, "<M-g>", function()
    require("omp_term").ghost()
  end, "omp: take the ghost text into the prompt")
  map("n", "<C-c>", function()
    local c = owner(pb)
    if c then
      console.send(c, vim.keycode(cfg.interrupt_key))
    end
  end, "omp: interrupt the agent")
  map("n", "q", "<Cmd>close<CR>", "omp: close prompt")
end

---@param c OmpConsole
---@return integer buf
local function ensure_buf(c)
  -- :bdelete leaves a valid buffer handle but removes its contents and mappings.
  if c.prompt_buf and vim.api.nvim_buf_is_loaded(c.prompt_buf) then
    return c.prompt_buf
  end
  local pb = vim.api.nvim_create_buf(false, true)
  vim.bo[pb].buftype = "nofile"
  vim.bo[pb].bufhidden = "hide"
  vim.bo[pb].swapfile = false
  vim.bo[pb].filetype = "omp-prompt"
  vim.b[pb].omp_console = c.buf
  vim.b[pb].omp_prompt_for = c.buf
  set_keymaps(pb)
  c.prompt_buf = pb
  return pb
end

---@param c OmpConsole
---@param opts { startinsert: boolean? }?
---@return integer win
function M.open(c, opts)
  opts = opts or {}
  local pb = ensure_buf(c)
  local pw = console.prompt_win(c) or console.win_of(pb)
  if not pw then
    local cw = console.win_of(c.buf) or console.show(c)
    console.before_prompt(c, cw)
    pw = vim.api.nvim_open_win(pb, true, {
      split = "below",
      win = cw,
      height = require("omp_term").config.prompt_height,
    })
    vim.wo[pw].winfixheight = true
    vim.wo[pw].wrap = true
    vim.wo[pw].linebreak = true
    vim.wo[pw].number = false
    vim.wo[pw].relativenumber = false
    vim.wo[pw].signcolumn = "no"
    c.prompt_win = pw
    vim.api.nvim_create_autocmd("WinClosed", {
      pattern = tostring(pw),
      once = true,
      callback = function()
        vim.schedule(function()
          console.follow(c)
        end)
      end,
    })
  else
    vim.api.nvim_set_current_win(pw)
  end
  if pw == c.prompt_win and c.prompt_lock_win ~= pw then
    vim.wo[pw].winfixbuf = true
    c.prompt_lock_win = pw
  end
  -- Coming back from the console's Normal mode leaves its cursor mid-scrollback, where it stops tailing output.
  console.follow(c)
  if opts.startinsert ~= false then
    vim.cmd("startinsert!")
  end
  return pw
end

--- Append text to the draft and put the cursor after it.
---@param c OmpConsole
---@param text string
function M.append(c, text)
  local pw = M.open(c, { startinsert = false })
  local pb = c.prompt_buf
  local lines = vim.api.nvim_buf_get_lines(pb, 0, -1, false)
  local last = #lines
  local tail = lines[last] or ""
  local parts = vim.split(text, "\n", { plain = true })
  parts[1] = tail .. parts[1]
  vim.api.nvim_buf_set_lines(pb, last - 1, last, false, parts)
  vim.api.nvim_win_set_cursor(pw, { last - 1 + #parts, #parts[#parts] })
  vim.cmd("startinsert!")
end

return M
