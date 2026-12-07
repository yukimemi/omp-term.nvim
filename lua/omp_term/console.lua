local M = {}

---@class OmpConsole
---@field buf integer terminal buffer
---@field job integer
---@field cwd string
---@field cmd string[]
---@field terminal_id string? omp breadcrumb identifier for a Windows console
---@field started_sec integer
---@field started_usec integer
---@field prompt_buf integer?
---@field prompt_win integer?
---@field host OmpHost? set when omp runs in a persistent headless host
---@field rpc integer? RPC channel to `host`
---@field scrolling integer[]? host cursor screen row, column and height while reviewing scrollback
---@field detached boolean? the console is closing on purpose; omp keeps running in its host
---@type table<integer, OmpConsole>
local consoles = {}
local last_buf
local augroup

local function changed()
  local sidebar = package.loaded["omp_term.sidebar"]
  if sidebar then
    sidebar.changed()
  end
end

local function cfg()
  return require("omp_term").config
end

---@param c OmpConsole?
---@return boolean
local function alive(c)
  return c ~= nil and vim.api.nvim_buf_is_valid(c.buf)
end

local function win_in_tab(buf, tab)
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_buf(w) == buf then
      return w
    end
  end
end

---@param buf integer
---@return integer? win in the current tabpage showing `buf`
function M.win_of(buf)
  return win_in_tab(buf, 0)
end

---@param c OmpConsole
---@return integer?
function M.prompt_win(c)
  local win = c.prompt_win
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == c.prompt_buf then
    return win
  end
end

local function close_orphan_prompt(c)
  local pw = M.prompt_win(c)
  if pw and not win_in_tab(c.buf, vim.api.nvim_win_get_tabpage(pw)) then
    pcall(vim.api.nvim_win_close, pw, true)
  end
end

---@param buf integer
---@return OmpConsole?
function M.get(buf)
  return consoles[buf]
end

--- The console the user means: the one under the cursor (or its prompt), else a visible one, else the last used.
--- Under the cursor of a crashed console there is none: acting on another console would send the text elsewhere.
---@return OmpConsole?
function M.current()
  local cur = vim.api.nvim_get_current_buf()
  if vim.b[cur].omp_exited then
    return nil
  end
  local c = consoles[cur] or consoles[vim.b[cur].omp_console]
  if alive(c) then
    return c
  end
  if alive(consoles[last_buf]) and M.win_of(last_buf) then
    return consoles[last_buf]
  end
  for _, other in pairs(consoles) do
    if alive(other) and M.win_of(other.buf) then
      return other
    end
  end
  if alive(consoles[last_buf]) then
    return consoles[last_buf]
  end
  for _, other in pairs(consoles) do
    if alive(other) then
      return other
    end
  end
end

--- Live consoles in creation order (buffer number).
---@return OmpConsole[]
function M.list()
  local out = {}
  for _, c in pairs(consoles) do
    if alive(c) then
      out[#out + 1] = c
    end
  end
  table.sort(out, function(a, b)
    return a.buf < b.buf
  end)
  return out
end

--- Send Neovim keys to the host, not to the omp process.
local function host_input(c, keys)
  local ok, accepted = pcall(vim.rpcrequest, c.rpc, "nvim_input", keys)
  if not ok or accepted == 0 then
    vim.notify("omp: host is not accepting input", vim.log.levels.ERROR)
    return false
  end
  return true
end

local function resume(c)
  if c.scrolling and host_input(c, [[<C-\><C-n>Gi]]) then
    c.scrolling = nil
  end
end

--- Move the host's real cursor and return its position within the remote UI's screen.
local function host_motion(c, keys)
  if not c.scrolling then
    if not host_input(c, [[<C-\><C-n>]]) then
      return
    end
    -- nvim_input queues keys. Wait for the host's Terminal-mode loop to exit
    -- before executing a Normal-mode command, or that loop can restore its cursor.
    local ready = vim.wait(500, function()
      local ok, mode = pcall(vim.rpcrequest, c.rpc, "nvim_get_mode")
      return ok and vim.startswith(mode.mode, "n")
    end, 10)
    if not ready then
      vim.notify("omp: cannot enter host Normal mode", vim.log.levels.ERROR)
      return
    end
  end
  local ok, view = pcall(
    vim.rpcrequest,
    c.rpc,
    "nvim_exec_lua",
    [[
      vim.cmd.normal({ args = { vim.keycode(...) }, bang = true })
      return { vim.fn.winline(), vim.fn.wincol(), vim.api.nvim_win_get_height(0) }
    ]],
    { keys }
  )
  if not ok then
    vim.notify("omp: cannot move host cursor", vim.log.levels.ERROR)
    return
  end
  return view
end

local function sync_cursor(c, win, view)
  if c.scrolling ~= view or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= c.buf then
    return
  end
  local last = vim.api.nvim_buf_line_count(c.buf)
  local top = math.max(1, last - view[3] + 1)
  local row = math.min(last, top + view[1] - 1)
  local col = math.max(0, vim.fn.virtcol2col(win, row, view[2]) - 1)
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ lnum = row, col = col, topline = top, leftcol = 0 })
  end)
end

local function scroll_keymaps(c)
  local function map(lhs, rhs, multiplier)
    vim.keymap.set("n", lhs, function()
      local count = multiplier and tostring(vim.v.count1 * multiplier)
        or (vim.v.count > 0 and tostring(vim.v.count) or "")
      local view = host_motion(c, count .. rhs)
      if view then
        c.scrolling = view
        local win = vim.api.nvim_get_current_win()
        sync_cursor(c, win, view)
        -- The remote UI and terminal buffer repaint asynchronously.
        vim.defer_fn(function()
          sync_cursor(c, win, view)
        end, 30)
      end
    end, { buffer = c.buf, desc = "omp: scroll host " .. lhs })
  end
  for _, key in ipairs({
    "gg",
    "G",
    "j",
    "k",
    "<Up>",
    "<Down>",
    "<C-u>",
    "<C-d>",
    "<C-b>",
    "<C-f>",
    "<C-y>",
    "<C-e>",
    "<PageUp>",
    "<PageDown>",
  }) do
    map(key, key)
  end
  map("<ScrollWheelUp>", "<C-y>", 3)
  map("<ScrollWheelDown>", "<C-e>", 3)
end

--- Read the real terminal buffer, rather than the remote UI's single screen.
---@param c OmpConsole
---@return string[]?
function M.lines(c)
  if not c.host then
    return vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
  end
  local ok, lines = pcall(vim.rpcrequest, c.rpc, "nvim_buf_get_lines", 0, 0, -1, false)
  if ok then
    return lines
  end
  vim.notify("omp: cannot read host scrollback", vim.log.levels.ERROR)
end

local function ensure_autocmds()
  if augroup then
    return
  end
  augroup = vim.api.nvim_create_augroup("omp_term", { clear = true })
  vim.api.nvim_create_autocmd({ "FocusGained", "TermLeave", "BufEnter" }, {
    group = augroup,
    callback = function()
      if cfg().checktime and next(consoles) and vim.fn.getcmdwintype() == "" then
        vim.cmd("silent! checktime")
      end
    end,
  })
  vim.api.nvim_create_autocmd("TermEnter", {
    group = augroup,
    callback = function(ev)
      local c = consoles[ev.buf]
      if c then
        resume(c)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = augroup,
    callback = function()
      for _, c in pairs(consoles) do
        local pw = c.prompt_win
        if pw and not M.prompt_win(c) then
          if vim.api.nvim_win_is_valid(pw) then
            vim.wo[pw].winfixbuf = false
          end
          c.prompt_win = nil
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("CmdlineLeave", {
    group = augroup,
    pattern = ":",
    callback = function()
      if vim.v.event.abort then
        return
      end
      local last_window = false
      if vim.fn.tabpagenr("$") == 1 then
        local normal_windows = 0
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          local config = vim.api.nvim_win_get_config(win)
          if config.relative == "" and not config.external then
            normal_windows = normal_windows + 1
          end
        end
        local config = vim.api.nvim_win_get_config(0)
        last_window = normal_windows == 1 and config.relative == "" and not config.external
      end
      local line = vim.fn.getcmdline()
      local chained = false
      while true do
        local ok, cmd = pcall(vim.api.nvim_parse_cmd, line, {})
        if not ok then
          return
        end
        if
          not cmd.bang
          and (
            cmd.cmd == "qall"
            or cmd.cmd == "wqall"
            or (
              (last_window or chained)
              and (cmd.cmd == "quit" or cmd.cmd == "wq" or cmd.cmd == "xit" or cmd.cmd == "exit")
            )
          )
        then
          break
        end
        line = cmd.nextcmd
        if line == "" then
          return
        end
        -- Earlier commands may change the window layout before the next quit executes.
        chained = true
      end
      for _, c in pairs(consoles) do
        if alive(c) and not c.host and vim.fn.jobwait({ c.job }, 0)[1] == -1 then
          vim.cmd("let v:event.abort = v:true")
          vim.schedule(function()
            vim.notify(
              "omp: a session is still running. Exit omp first or use :qa! to force quit.",
              vim.log.levels.WARN
            )
          end)
          return
        end
      end
    end,
  })
  -- The prompt split only makes sense next to its console.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function()
      vim.schedule(function()
        for _, c in pairs(consoles) do
          close_orphan_prompt(c)
        end
      end)
    end,
  })
end

local function open_window(buf)
  local owner = consoles[vim.api.nvim_get_current_buf()] or consoles[vim.b.omp_console]
  local owner_win = owner and M.win_of(owner.buf)
  if owner_win then
    vim.api.nvim_set_current_win(owner_win)
  end
  vim.cmd(cfg().opener)
  local win = vim.api.nvim_get_current_win()
  buf = buf or vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(win, buf)
  if owner then
    close_orphan_prompt(owner)
  end
  return win, buf
end

---@param c OmpConsole
---@return integer win
function M.show(c)
  local win = open_window(c.buf)
  return win
end

---@param c OmpConsole
function M.focus(c)
  local win = M.win_of(c.buf) or M.show(c)
  vim.api.nvim_set_current_win(win)
  last_buf = c.buf
end

---@param buf integer
---@param code integer
local function on_exit(buf, code)
  local c = consoles[buf]
  consoles[buf] = nil
  local detached = c ~= nil and c.detached
  if c and c.rpc then
    pcall(vim.fn.chanclose, c.rpc)
  end
  -- omp's breadcrumb goes with omp. If only the remote-UI client died, the host (and omp) still runs.
  local ended = c ~= nil and not detached
  if c and c.host and not detached then
    local host_code = require("omp_term.host").take_exit(c.host)
    code = host_code or code
    ended = host_code ~= nil
  end
  if ended then
    require("omp_term.sessions").cleanup(c)
  end
  changed()
  if last_buf == buf then
    last_buf = nil
  end
  local pw = c and M.prompt_win(c)
  if pw then
    pcall(vim.api.nvim_win_close, pw, true)
  end
  -- A clean exit leaves nothing to read; a crash keeps its output on screen.
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if code == 0 or detached then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  else
    vim.b[buf].omp_exited = true
  end
end

---@param argv string[] job showing omp: omp itself, or a `--remote-ui` client of its host
---@param o { cwd: string, cmd: string[], env: table<string, string>?, terminal_id: string?, host: OmpHost? }
---@return OmpConsole?
local function start(argv, o)
  ensure_autocmds()
  local rpc
  if o.host then
    rpc = require("omp_term.host").connect(o.host)
    if not rpc then
      vim.notify("omp: the detached session is no longer running", vim.log.levels.ERROR)
      return nil
    end
    -- Upgrade older hosts without waiting for a potentially unresponsive host.
    local ok, sent = pcall(vim.fn.rpcnotify, rpc, "nvim_set_option_value", "termguicolors", true, vim.empty_dict())
    if not ok or sent == 0 then
      pcall(vim.fn.chanclose, rpc)
      vim.notify("omp: the detached session is no longer running", vim.log.levels.ERROR)
      return nil
    end
  end
  local win, buf = open_window()
  local started_sec, started_usec = vim.uv.gettimeofday()
  local ok, job = pcall(function()
    local id
    vim.api.nvim_buf_call(buf, function()
      id = vim.fn.jobstart(argv, {
        term = true,
        cwd = o.cwd,
        env = o.env,
        on_exit = function(_, code)
          vim.schedule(function()
            on_exit(buf, code)
          end)
        end,
      })
    end)
    return id
  end)
  if not ok or job <= 0 then
    if rpc then
      pcall(vim.fn.chanclose, rpc)
    end
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.notify("omp: failed to start `" .. table.concat(argv, " ") .. "`: " .. tostring(job), vim.log.levels.ERROR)
    return nil
  end
  local c = {
    buf = buf,
    job = job,
    cwd = o.cwd,
    cmd = o.cmd,
    terminal_id = o.terminal_id,
    host = o.host,
    rpc = rpc,
    started_sec = started_sec,
    started_usec = started_usec,
  }
  consoles[buf] = c
  last_buf = buf
  changed()
  if cfg().keymaps then
    vim.keymap.set("n", "<CR>", function()
      require("omp_term").prompt()
    end, { buffer = buf, desc = "omp: open prompt" })
    if c.host then
      scroll_keymaps(c)
    end
  end
  local leave = cfg().terminal_normal
  if leave and cfg().keymaps then
    vim.keymap.set("t", leave, [[<C-\><C-n>]], { buffer = buf, desc = "omp: leave Terminal mode" })
  end
  vim.cmd("startinsert")
  return c
end

---@param cmd string[]
---@param cwd string? working directory for omp; default Neovim's cwd
---@return OmpConsole?
function M.open(cmd, cwd)
  cwd = cwd or vim.uv.cwd() or "."
  local terminal_env, terminal_id = require("omp_term.sessions").terminal_env()
  if not cfg().persistent then
    return start(cmd, { cwd = cwd, cmd = cmd, env = terminal_env, terminal_id = terminal_id })
  end
  local host, err = require("omp_term.host").spawn(cmd, cwd, terminal_env, terminal_id)
  if not host then
    vim.notify("omp: failed to start `" .. table.concat(cmd, " ") .. "`: " .. tostring(err), vim.log.levels.ERROR)
    return nil
  end
  return M.reattach(host)
end

--- Show a running host in a new console window.
---@param host OmpHost
---@return OmpConsole?
function M.reattach(host)
  return start({ vim.v.progpath, "--server", host.pipe, "--remote-ui" }, {
    cwd = host.cwd,
    cmd = host.cmd,
    terminal_id = host.terminal_id,
    host = host,
    -- The client runs inside Neovim's RGB-capable terminal, even if the outer UI is not a TUI.
    env = { COLORTERM = "truecolor" },
  })
end

--- Close the console but leave omp running in its host. Only persistent consoles can detach.
---@param c OmpConsole
---@return boolean
function M.detach(c)
  if not c.host or not alive(c) then
    return false
  end
  c.detached = true
  vim.fn.jobstop(c.job)
  return true
end

--- Scroll the console window to the end of the output. Splitting or closing the prompt resizes the
--- terminal, which otherwise leaves a Normal-mode view at the top of the scrollback.
---@param c OmpConsole
function M.follow(c)
  resume(c)
  local function go()
    local win = not c.scrolling and alive(c) and M.win_of(c.buf)
    if win then
      vim.api.nvim_win_call(win, function()
        vim.cmd("normal! G")
      end)
    end
  end
  go()
  -- The terminal repaints asynchronously after the resize.
  vim.defer_fn(go, 50)
end

--- Write raw bytes to omp's terminal input.
---@param c OmpConsole
---@param data string
---@return boolean
function M.send(c, data)
  if data == "" then
    return true
  end
  if not alive(c) then
    vim.notify("omp: console is not accepting input", vim.log.levels.ERROR)
    return false
  end
  if c.host then
    resume(c)
    -- Straight to omp's terminal in the host: no detour through the remote UI's key parsing.
    local ok, sent = pcall(vim.rpcnotify, c.rpc, "nvim_exec_lua", "return _G.omp_term_send(...)", { data })
    if not ok or sent == 0 then
      vim.notify("omp: console is not accepting input", vim.log.levels.ERROR)
      return false
    end
  elseif vim.fn.chansend(c.job, data) == 0 then
    vim.notify("omp: console is not accepting input", vim.log.levels.ERROR)
    return false
  end
  return true
end

---@param text string
---@return string
local function as_paste(text)
  if cfg().bracketed_paste then
    return "\27[200~" .. text .. "\27[201~"
  end
  return text
end

--- Put text into omp's composer without submitting it.
---@param c OmpConsole
---@param text string
function M.paste(c, text)
  if text ~= "" then
    M.send(c, as_paste(text))
  end
end

--- Send text and press Enter in omp.
---@param c OmpConsole
---@param text string
function M.submit(c, text)
  if not M.send(c, as_paste(text)) then
    return
  end
  vim.defer_fn(function()
    if alive(c) then
      M.send(c, "\r")
      local win = M.win_of(c.buf)
      if win then
        pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(c.buf), 0 })
      end
    end
  end, cfg().submit_delay)
end

return M
