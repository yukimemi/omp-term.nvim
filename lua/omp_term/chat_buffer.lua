local M = {}
local api = vim.api
local headings_ns = api.nvim_create_namespace("omp_term_chat_headings")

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
  api.nvim_win_call(win, function()
    vim.cmd("enew")
  end)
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
