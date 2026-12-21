local M = {}
local api = vim.api

function M.scratch(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].filetype = filetype
  return buf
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
    c.prompt_win = api.nvim_get_current_win()
    api.nvim_win_set_buf(c.prompt_win, c.draft)
  end
  vim.cmd("startinsert!")
end

function M.render(c, lines, first)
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
  last = api.nvim_buf_line_count(c.buf)
  for _, win in ipairs(follow) do
    api.nvim_win_set_cursor(win, { last, 0 })
  end
end

function M.lines_for(label, text)
  if text == "" then
    return {}
  end
  local lines = { "## " .. label, "" }
  vim.list_extend(lines, vim.split(text:gsub("\r\n", "\n"), "\n", { plain = true }))
  lines[#lines + 1] = ""
  return lines
end

return M
