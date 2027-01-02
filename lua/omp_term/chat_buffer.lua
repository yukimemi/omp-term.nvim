local M = {}
local api = vim.api
local headings_ns = api.nvim_create_namespace("omp_term_chat_headings")

-- A console also keeps its buffer in a hidden window, which is no place for a prompt to belong to.
local function shows(win, buf)
  return api.nvim_win_get_buf(win) == buf and not api.nvim_win_get_config(win).hide
end

-- A prompt split belongs to the transcript in `vim.b.omp_prompt_for`; it goes once its tabpage no longer shows that.
-- Left behind, the next transcript's prompt would open a second one.
function M.close_orphan_prompts()
  for _, win in ipairs(api.nvim_list_wins()) do
    local owner = api.nvim_win_is_valid(win) and vim.b[api.nvim_win_get_buf(win)].omp_prompt_for
    if owner then
      local shown = vim.iter(api.nvim_tabpage_list_wins(api.nvim_win_get_tabpage(win))):any(function(other)
        return shows(other, owner)
      end)
      if not shown then
        -- The tab's last window stays with an empty buffer; a console's prompt is locked to its buffer.
        vim.wo[win].winfixbuf = false
        vim.wo[win].winfixheight = false
        pcall(M.hide_win, win)
      end
    end
  end
end

--- Move out of a prompt split, which is no place for a transcript: it is small, and a console's is locked with
--- 'winfixbuf', which makes `enew` fail. Prefer the prompt's own transcript window. The previous window stays
--- what it was, so an opener's `wincmd p` does not lead back into the prompt.
function M.leave_prompt()
  local owner = vim.b.omp_prompt_for
  if not owner then
    return
  end
  local target
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local buf = api.nvim_win_get_buf(win)
    if shows(win, owner) then
      target = win
      break
    end
    if
      not target
      and api.nvim_win_get_config(win).relative == ""
      and not vim.wo[win].winfixbuf
      and not vim.b[buf].omp_prompt_for
      and vim.bo[buf].filetype ~= "omp-sessions"
    then
      target = win
    end
  end
  if target then
    local previous = vim.fn.win_getid(vim.fn.winnr("#"))
    api.nvim_set_current_win(target)
    if previous ~= 0 and previous ~= target then
      vim.cmd("noautocmd call win_gotoid(" .. previous .. ") | noautocmd call win_gotoid(" .. target .. ")")
    end
  else
    -- Only the prompt is left: let the transcript take its window over.
    vim.wo.winfixbuf = false
    vim.wo.winfixheight = false
  end
end

local group = api.nvim_create_augroup("omp_term_prompts", { clear = true })
api.nvim_create_autocmd("WinClosed", {
  group = group,
  callback = function()
    vim.schedule(M.close_orphan_prompts)
  end,
})
-- Only a transcript taking over counts: a plugin borrowing the transcript's window hands it back.
api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
  group = group,
  callback = function(ev)
    if vim.b[ev.buf].omp_transcript then
      vim.schedule(M.close_orphan_prompts)
    end
  end,
})

function M.scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].filetype = filetype
  return buf
end

function M.open_browser(url)
  local launcher, err = vim.ui.open(url)
  if err then
    return vim.notify("omp: " .. err, vim.log.levels.WARN)
  end
  if launcher then
    -- wait() kills a launcher that is still running, and that can be the browser itself.
    vim.defer_fn(function()
      -- explorer.exe, the WSL fallback, exits with 1 even when it opened the page.
      if launcher.cmd[1] ~= "explorer.exe" and launcher:is_closing() and launcher:wait().code ~= 0 then
        vim.notify("omp: could not open the browser: " .. url, vim.log.levels.WARN)
      end
    end, 1000)
  end
end

function M.bind_browser(buf, open)
  api.nvim_buf_create_user_command(buf, "OmpChatBrowser", open, {})
  if require("omp_term").config.keymaps then
    vim.keymap.set("n", "gx", open, { buffer = buf, desc = "omp: open chat in browser" })
  end
end

-- A transcript can contain links; keep gx on them working as it does everywhere else.
function M.bind_transcript_browser(buf, open)
  M.bind_browser(buf, open)
  if require("omp_term").config.keymaps then
    vim.keymap.set("n", "gx", function()
      -- expand() raises an error on a blank line.
      local ok, target = pcall(vim.fn.expand, "<cfile>")
      if ok and target:match("^https?://") then
        M.open_browser(target)
      else
        open()
      end
    end, { buffer = buf, desc = "omp: open link or chat in browser" })
  end
end

function M.hide_win(win)
  for _, other in ipairs(api.nvim_tabpage_list_wins(api.nvim_win_get_tabpage(win))) do
    if other ~= win and api.nvim_win_get_config(other).relative == "" then
      return api.nvim_win_hide(win)
    end
  end
  -- `:enew` would reuse an empty prompt buffer, which then still shows in the window.
  api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
end

function M.show_prompt(c)
  c.ensure_draft()
  local tab = api.nvim_get_current_tabpage()
  local prompt_win
  for _, win in ipairs(vim.fn.win_findbuf(c.draft)) do
    if api.nvim_win_get_tabpage(win) == tab then
      prompt_win = win
      break
    end
  end
  if prompt_win then
    api.nvim_set_current_win(prompt_win)
  else
    vim.cmd("belowright " .. require("omp_term").config.prompt_height .. "split")
    api.nvim_win_set_buf(0, c.draft)
  end
  vim.cmd("startinsert!")
end

function M.render(c, lines, first)
  api.nvim_buf_clear_namespace(c.buf, headings_ns, first, -1)
  local headings = {}
  for i, line in ipairs(lines) do
    if type(line) == "table" then
      headings[i] = line.group
      lines[i] = line.text
    end
  end

  local last = api.nvim_buf_line_count(c.buf)
  local follow = {}
  for _, win in ipairs(vim.fn.win_findbuf(c.buf)) do
    if api.nvim_win_get_cursor(win)[1] == last then
      follow[#follow + 1] = win
    end
  end
  vim.bo[c.buf].modifiable = true
  api.nvim_buf_set_lines(c.buf, first, -1, false, lines)
  vim.bo[c.buf].modifiable = false
  for i, group in pairs(headings) do
    api.nvim_buf_set_extmark(c.buf, headings_ns, first + i - 1, 0, { end_col = #lines[i], hl_group = group })
  end
  last = api.nvim_buf_line_count(c.buf)
  for _, win in ipairs(follow) do
    api.nvim_win_set_cursor(win, { last, 0 })
  end
end

function M.lines_for(label, text, group)
  if text == "" then
    return {}
  end
  local lines = { { text = "## " .. label, group = group }, "" }
  vim.list_extend(lines, vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true }))
  lines[#lines + 1] = ""
  return lines
end

return M
