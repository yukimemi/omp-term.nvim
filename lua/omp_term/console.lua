local M = {}

---@class OmpConsole
---@field buf integer terminal buffer
---@field job integer terminal job, or for a persistent console the channel of its terminal buffer
---@field cwd string
---@field cmd string[]
---@field profile string? absent when reattaching to an older host
---@field terminal_id string? omp breadcrumb identifier for a Windows console
---@field started_sec integer
---@field started_usec integer
---@field prompt_buf integer?
---@field prompt_win integer? split created for the prompt
---@field prompt_lock_win integer? window locked to the prompt with 'winfixbuf'
---@field height_win integer? hidden window that keeps the terminal as tall as it is without the prompt split
---@field host OmpHost? set when omp runs in a persistent headless host
---@field rpc integer? RPC channel to `host`
---@field feed fun(data: string)? render host output without forwarding terminal replies
---@field size integer[]? terminal width and height last sent to `host`
---@field gutters table<integer, integer> width of the gutter in each window when it was last drawn
---@field held OmpHeldOutput? output collected until omp has rewritten its transcript
---@field tail string? last bytes of the previous relayed output, where a sequence split across reads begins
---@field paused OmpPausedRewrite? the last rewrite, rendered because nothing came any more; it may still go on
---@field detached boolean? the console is closing on purpose; omp keeps running in its host
---@field visited integer? when the cursor last entered or left the console or its prompt, in ms

---@class OmpHeldOutput
---@field parts string[]
---@field timer uv.uv_timer_t
---@field quiet integer loop time (ms) when the rewrite counts as complete
---@field limit integer loop time (ms) to render what there is even so
---@field stop integer loop time (ms) to give up
---@field rewriting boolean? omp has cleared the scrollback
---@field checked boolean? output that had already arrived got its turn since `quiet` passed
---@field repainted boolean? the whole screen was repainted
---@field resume_by integer? the deadline of the pause this continues

---@class OmpPausedRewrite
---@field resume_by integer loop time (ms) after which output is not part of the rewrite any more
---@field stop integer see OmpHeldOutput
---@field lines integer lines that came since the rewrite paused

local chat_buffer = require("omp_term.chat_buffer")

---@type table<integer, OmpConsole>
local consoles = {}
local last_buf
local augroup
local watcher
local redraw_pending = false
local windows = vim.fn.has("win32") == 1

-- Behind ConPTY, omp answers every resize by clearing the scrollback and writing its whole transcript again, one
-- piece of history and one full screen at a time. It hides the pieces in synchronized updates (DEC 2026), but ConPTY
-- drops those and sends hundreds of half-written screens instead. They are collected and rendered at once.
local CLEAR_SCROLLBACK = "\27[3J"
-- Starts each screen ConPTY repaints as a whole: several per second during a rewrite, none in normal output.
local FULL_REPAINT = "\27[H"
-- Times in ms: for a rewrite to start after a resize, without a full repaint to end it, between two renderings of a
-- long rewrite, and to give up waiting. On a busy machine a rewrite took 670 ms to start, paused for 270 ms, and took
-- 10 s in total.
local REWRITE_START = 1000
local REWRITE_QUIET = 500
local REWRITE_LIMIT = 10000
local REWRITE_STOP = 60000
-- A full repaint, or this many lines, this long after the end of a rewrite (ms) means it was only a pause.
local REWRITE_RESUME = 5000
local REWRITE_LINES = 10
local SHOW_CURSOR = "\27[?25h"
-- The terminal stays as it is while it leaves no more than this many columns unused: they cost less than a rewrite.
local WIDTH_SLACK = 4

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
  local c = consoles[buf]
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_buf(w) == buf and not (c and c.height_win == w) then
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

--- Render the collected output.
---@param c OmpConsole
local function release(c)
  local held = c.held
  if not held then
    return
  end
  c.held = nil
  held.timer:close()
  if held.parts[1] and alive(c) then
    c.feed(table.concat(held.parts))
  end
end

--- Render the collected output up to its last complete screen: omp shows the cursor again at the end of each.
---@param c OmpConsole
---@param held OmpHeldOutput
---@return boolean rendered false when no screen was complete
local function release_complete(c, held)
  local data = table.concat(held.parts)
  local _, last = data:find("^.*" .. vim.pesc(SHOW_CURSOR))
  if not last then
    return false
  end
  held.parts = { data:sub(last + 1) }
  if alive(c) then
    c.feed(data:sub(1, last))
  end
  return true
end

---@param c OmpConsole
---@param held OmpHeldOutput
local function await_rewrite(c, held)
  held.timer:start(
    math.max(0, math.min(held.quiet, held.limit) - vim.uv.now()),
    0,
    vim.schedule_wrap(function()
      if c.held ~= held then
        return
      end
      local now = vim.uv.now()
      if now >= held.stop or (now >= held.limit and not held.rewriting) then
        release(c)
        return
      end
      if now >= held.quiet then
        if held.checked then
          release(c)
          -- Only a rewrite omp began by clearing the scrollback can go on; other output that pauses is at its end.
          -- Lines alone can be normal output, so they do not extend the time.
          local resume_by = held.repainted and now + REWRITE_RESUME or held.resume_by or now + REWRITE_RESUME
          c.paused = held.rewriting and { resume_by = resume_by, stop = held.stop, lines = 0 } or nil
          return
        end
        -- Neovim may have been busy all the while, with more output waiting to be read.
        held.checked = true
        held.quiet = now + 50
      end
      if now >= held.limit then
        -- No screen completed for as long: this is not a rewrite to wait for, so render what there is.
        if not release_complete(c, held) then
          release(c)
          return
        end
        held.limit = math.min(now + REWRITE_LIMIT, held.stop)
      end
      await_rewrite(c, held)
    end)
  )
end

--- Collect output instead of rendering it for at least `ms` more.
---@param c OmpConsole
---@param ms integer
---@param rewriting boolean? omp is rewriting its transcript, not only about to
local function hold(c, ms, rewriting)
  local now = vim.uv.now()
  local held = c.held
  c.paused = nil
  if not held then
    held = {
      parts = {},
      timer = assert(vim.uv.new_timer()),
      quiet = now + ms,
      limit = now + REWRITE_LIMIT,
      stop = now + REWRITE_STOP,
    }
    c.held = held
    await_rewrite(c, held)
  end
  -- The timer looks at this when it fires, and waits again.
  held.quiet = math.max(held.quiet, now + ms)
  held.checked = false
  held.rewriting = held.rewriting or rewriting
end

--- Collect output again if the last rewrite only paused.
---@param c OmpConsole
---@param paused OmpPausedRewrite
---@param data string
---@param repaints boolean
local function resume(c, paused, data, repaints)
  if vim.uv.now() >= math.min(paused.resume_by, paused.stop) then
    c.paused = nil
    return
  end
  local _, lines = data:gsub("\n", "")
  paused.lines = paused.lines + lines
  if repaints or paused.lines >= REWRITE_LINES then
    hold(c, REWRITE_QUIET, true)
    c.held.stop, c.held.resume_by = paused.stop, paused.resume_by
  end
end

--- Height of a console window without the prompt split right below it.
---@param c OmpConsole
---@param info vim.fn.getwininfo.ret.item
---@return integer? height nil when the prompt is not there
local function unsplit_height(c, info)
  local pw = c.prompt_win
  if not pw or not vim.api.nvim_win_is_valid(pw) then
    return nil
  end
  local below = vim.fn.getwininfo(pw)[1]
  local top = info.winrow + info.winbar
  local gap = below.winrow - top - info.height
  if below.tabnr ~= info.tabnr or below.wincol ~= info.wincol or below.width ~= info.width or gap < 0 or gap > 1 then
    return nil
  end
  return below.winrow + below.winbar + below.height - top
end

--- Width of the hidden window: the terminal keeps its size when that is briefly the only window on the buffer.
---@param c OmpConsole
---@param info table getwininfo() of the console window
---@return integer
local function hidden_width(c, info)
  local width = c.size and c.size[1] or info.width - (c.gutters[info.winid] or info.textoff)
  return math.max(width, 1)
end

--- Keep the terminal at least `height` tall. Opening the prompt would otherwise shrink it, and omp would rewrite its
--- transcript. Neovim sizes a terminal to the largest of its windows, hidden ones included.
---@param c OmpConsole
---@param info table? getwininfo() of the console window; nil to follow the visible windows again
---@param height integer? nil or less than 1 to follow the visible windows again
local function keep_height(c, info, height)
  local win = c.height_win
  if win and not vim.api.nvim_win_is_valid(win) then
    win = nil
  end
  if not info or not height or height < 1 then
    c.height_win = nil
    if win then
      pcall(vim.api.nvim_win_close, win, true)
    end
    return
  end
  local width = hidden_width(c, info)
  if not win then
    c.height_win = vim.api.nvim_open_win(c.buf, false, {
      relative = "editor",
      row = 0,
      col = 0,
      width = width,
      height = height,
      hide = true,
      focusable = false,
      noautocmd = true,
      style = "minimal",
    })
  elseif vim.api.nvim_win_get_height(win) ~= height or vim.api.nvim_win_get_width(win) ~= width then
    vim.api.nvim_win_set_config(win, { width = width, height = height })
  end
end

--- The prompt's window counts whatever it shows: a plugin that borrows it for a moment must not resize the terminal.
---@param c OmpConsole
local function sync_height(c)
  local pw = c.prompt_win
  local win = pw and vim.api.nvim_win_is_valid(pw) and win_in_tab(c.buf, vim.api.nvim_win_get_tabpage(pw))
  local info = win and vim.fn.getwininfo(win)[1]
  keep_height(c, info, info and unsplit_height(c, info))
end

--- Call before splitting the console window `win` for the prompt.
---@param c OmpConsole
---@param win integer
function M.before_prompt(c, win)
  local info = vim.fn.getwininfo(win)[1]
  keep_height(c, info, info.height)
  -- Lets go again if the split fails.
  vim.schedule(function()
    if alive(c) then
      sync_height(c)
    end
  end)
end

--- Columns the gutter still grows by until the scrollback is full, if it shows line numbers.
---@param win integer
---@param buf integer
---@return integer
local function gutter_growth(win, buf)
  local column, least = vim.wo[win].statuscolumn, 1
  if column ~= "" then
    local ok, first = pcall(vim.api.nvim_eval_statusline, column, { winid = win, use_statuscol_lnum = 1 })
    if not ok or not first.str:find("%d") then
      return 0
    end
  elseif vim.wo[win].number then
    least = vim.wo[win].numberwidth - 1
  else
    return 0
  end
  local most = vim.bo[buf].scrollback + vim.api.nvim_win_get_height(win)
  local lines = vim.api.nvim_buf_line_count(buf)
  return math.max(0, math.max(#tostring(most), least) - math.max(#tostring(lines), least))
end

--- Match Neovim's terminal dimensions: take the largest text width and height across its windows.
--- Behind ConPTY, leave room for the gutter to grow, and keep the width while it fits: a wider line number would
--- otherwise make omp rewrite its transcript, which changes the number of lines and so the gutter again.
---@param c OmpConsole
local function sync_size(c)
  local w, h, room = 0, 0, 0
  local widths = {}
  for _, win in ipairs(vim.fn.win_findbuf(c.buf)) do
    -- Neovim only knows the gutter's width right after drawing it. A window without one will be drawn soon.
    local gutter = win ~= c.height_win and c.gutters[win]
    if gutter then
      local info = vim.fn.getwininfo(win)[1]
      widths[win] = info.width - gutter
      w = math.max(w, widths[win])
      h = math.max(h, unsplit_height(c, info) or info.height)
    end
  end
  if w < 1 or h < 1 then
    return
  end
  local size = c.size
  if windows then
    local fits = size and size[1] <= w
    if not fits or w - size[1] > WIDTH_SLACK then
      for win, width in pairs(widths) do
        room = math.max(room, width - gutter_growth(win, c.buf))
      end
    end
    w = fits and room - size[1] <= WIDTH_SLACK and size[1] or math.max(room, 1)
  end
  if size and size[1] == w and size[2] == h then
    return
  end
  c.size = { w, h }
  if windows then
    hold(c, REWRITE_START)
  end
  pcall(vim.rpcnotify, c.rpc, "nvim_exec_lua", "return _G.omp_term_resize(...)", { w, h })
end

local function neovide_redraw_enabled()
  return cfg().neovide_redraw and vim.g.neovide
end

local function has_visible_console(buf)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local shown = vim.api.nvim_win_get_buf(win)
    if (not buf or shown == buf) and consoles[shown] and not vim.api.nvim_win_get_config(win).hide then
      return true
    end
  end
  return false
end

-- Neovide's pixels aren't observable from Lua. Repaint in batches rather than reloading a buffer
-- or forcing a redraw for every terminal write.
local function queue_redraw(buf)
  if redraw_pending or not neovide_redraw_enabled() or not has_visible_console(buf) then
    return
  end
  redraw_pending = true
  vim.defer_fn(function()
    redraw_pending = false
    if neovide_redraw_enabled() and has_visible_console() and vim.fn.mode() ~= "r" then
      vim.cmd("redraw!")
    end
  end, 250)
end

local function ensure_autocmds()
  if augroup then
    return
  end
  augroup = vim.api.nvim_create_augroup("omp_term", { clear = true })
  -- The gutter can grow during redraw without firing WinResized. A wider PTY then makes
  -- in-place updates wrap into scrollback. Measure after the status column has been drawn.
  ---@type table<integer, OmpConsole>
  local drawn = {}
  vim.api.nvim_set_decoration_provider(vim.api.nvim_create_namespace("omp_term_resize"), {
    on_start = function()
      return next(consoles) ~= nil
    end,
    on_win = function(_, win, buf)
      drawn[win] = consoles[buf]
      return false
    end,
    on_end = function()
      for win, c in pairs(drawn) do
        c.gutters[win] = vim.fn.getwininfo(win)[1].textoff
      end
      for win, c in pairs(drawn) do
        drawn[win] = nil
        if c.host then
          sync_size(c)
        end
        local hidden = c.height_win
        if hidden and vim.api.nvim_win_is_valid(hidden) then
          -- Windows cannot be changed while drawing.
          if hidden_width(c, vim.fn.getwininfo(win)[1]) ~= vim.api.nvim_win_get_width(hidden) then
            vim.schedule(function()
              if alive(c) then
                sync_height(c)
              end
            end)
          end
        end
      end
    end,
  })
  if vim.g.neovide then
    vim.api.nvim_create_autocmd({ "BufWinEnter", "TabEnter", "WinScrolled", "FocusGained" }, {
      group = augroup,
      callback = function()
        queue_redraw()
      end,
    })
  end
  vim.api.nvim_create_autocmd({ "FocusGained", "TermLeave", "BufEnter" }, {
    group = augroup,
    callback = function()
      if cfg().checktime and next(consoles) and vim.fn.getcmdwintype() == "" then
        vim.cmd("silent! checktime")
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized", "BufWinEnter", "WinClosed", "TabEnter" }, {
    group = augroup,
    callback = function()
      vim.schedule(function()
        for _, c in pairs(consoles) do
          if alive(c) then
            sync_height(c)
            if c.host then
              sync_size(c)
            end
          end
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = augroup,
    callback = function()
      for _, c in pairs(consoles) do
        local pw = c.prompt_lock_win
        if pw then
          if not vim.api.nvim_win_is_valid(pw) then
            c.prompt_lock_win = nil
          elseif vim.api.nvim_win_get_buf(pw) ~= c.prompt_buf then
            vim.wo[pw].winfixbuf = false
            c.prompt_lock_win = nil
          end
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
end

---@param buf integer?
---@param win integer? reuse this window while it exists
local function open_window(buf, win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    local owner = consoles[vim.api.nvim_get_current_buf()] or consoles[vim.b.omp_console]
    local owner_win = owner and M.win_of(owner.buf)
    if owner_win then
      vim.api.nvim_set_current_win(owner_win)
    end
    require("omp_term").open_window()
    win = vim.api.nvim_get_current_win()
  end
  buf = buf or vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(win, buf)
  chat_buffer.close_orphan_prompts()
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
---@param ended boolean omp itself is gone, not only this console's view of it
local function on_exit(buf, code, ended)
  local c = consoles[buf]
  if not c then
    return
  end
  local sidebar = not ended and c.host and package.loaded["omp_term.sidebar"]
  if sidebar then
    sidebar.detached(c)
  end
  consoles[buf] = nil
  release(c)
  keep_height(c, nil, nil)
  if c.host then
    pcall(vim.fn.chanclose, c.rpc)
    pcall(vim.fn.chanclose, c.job)
  end
  -- omp's breadcrumb goes with omp. A detached console leaves omp running in its host.
  if ended then
    require("omp_term.sessions").cleanup(c)
  end
  changed()
  if last_buf == buf then
    last_buf = nil
  end
  local pw = M.prompt_win(c)
  if pw then
    pcall(vim.api.nvim_win_close, pw, true)
  end
  -- A clean exit leaves nothing to read; a crash keeps its output on screen.
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if code == 0 or c.detached then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  else
    vim.b[buf].omp_exited = true
  end
end

---@param c OmpConsole
local function set_keymaps(c)
  if cfg().keymaps then
    vim.keymap.set("n", "<CR>", function()
      require("omp_term").prompt()
    end, { buffer = c.buf, desc = "omp: open prompt" })
  end
  local leave = cfg().terminal_normal
  if leave and cfg().keymaps then
    vim.keymap.set("t", leave, [[<C-\><C-n>]], { buffer = c.buf, desc = "omp: leave Terminal mode" })
  end
end

---@param c OmpConsole
local function register(c)
  consoles[c.buf] = c
  vim.b[c.buf].omp_transcript = true
  last_buf = c.buf
  if neovide_redraw_enabled() then
    vim.api.nvim_buf_attach(c.buf, false, {
      on_lines = function(_, buf)
        queue_redraw(buf)
      end,
    })
    queue_redraw(c.buf)
  end
  changed()
  set_keymaps(c)
  if vim.api.nvim_get_current_buf() == c.buf then
    vim.cmd("startinsert")
  end
end

---@param o { cwd: string, cmd: string[], env: table<string, string>?, terminal_id: string?, win: integer? }
---@return OmpConsole?
local function start(o)
  ensure_autocmds()
  local previous = o.win and vim.api.nvim_win_is_valid(o.win) and vim.api.nvim_win_get_buf(o.win)
  local win, buf = open_window(nil, o.win)
  local started_sec, started_usec = vim.uv.gettimeofday()
  local profile
  local ok, job = pcall(function()
    local id
    vim.api.nvim_buf_call(buf, function()
      profile = require("omp_term.sessions").launch_profile(o.cmd, o.env)
      id = vim.fn.jobstart(o.cmd, {
        term = true,
        cwd = o.cwd,
        env = o.env,
        on_exit = function(_, code)
          vim.schedule(function()
            on_exit(buf, code, true)
          end)
        end,
      })
    end)
    return id
  end)
  if not ok or job <= 0 then
    if previous then
      vim.api.nvim_win_set_buf(win, previous)
    else
      pcall(vim.api.nvim_win_close, win, true)
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.notify("omp: failed to start `" .. table.concat(o.cmd, " ") .. "`: " .. tostring(job), vim.log.levels.ERROR)
    return nil
  end
  local c = {
    buf = buf,
    job = job,
    cwd = o.cwd,
    cmd = o.cmd,
    profile = profile,
    terminal_id = o.terminal_id,
    started_sec = started_sec,
    started_usec = started_usec,
    gutters = {},
  }
  register(c)
  return c
end

---@param cmd string[]
---@param cwd string? working directory for omp; default Neovim's cwd
---@param win integer? reuse this window while it exists
---@return OmpConsole?
function M.open(cmd, cwd, win)
  cwd = cwd or vim.uv.cwd() or "."
  local terminal_env, terminal_id = require("omp_term.sessions").terminal_env()
  if not cfg().persistent then
    return start({ cwd = cwd, cmd = cmd, env = terminal_env, terminal_id = terminal_id, win = win })
  end
  -- Until the opener runs, use the current window as the best guess at the console's size.
  local size_win = win and vim.api.nvim_win_is_valid(win) and win or 0
  local size = { vim.api.nvim_win_get_width(size_win), vim.api.nvim_win_get_height(size_win) }
  local host, err = require("omp_term.host").spawn(cmd, cwd, terminal_env, terminal_id, size)
  if not host then
    vim.notify("omp: failed to start `" .. table.concat(cmd, " ") .. "`: " .. tostring(err), vim.log.levels.ERROR)
    return nil
  end
  return M.reattach(host, win)
end

--- A host that dies without saying so (killed, crashed) only shows as a closed RPC channel.
local function watch()
  if watcher then
    return
  end
  watcher = assert(vim.uv.new_timer())
  watcher:start(
    1000,
    1000,
    vim.schedule_wrap(function()
      local any = false
      for buf, c in pairs(consoles) do
        if c.host then
          if not alive(c) then
            -- The buffer was wiped: nothing shows omp any more, but it keeps running.
            c.detached = true
            on_exit(buf, 0, false)
          elseif next(vim.api.nvim_get_chan_info(c.rpc)) == nil then
            local code = require("omp_term.host").take_exit(c.host)
            on_exit(buf, code or 1, code ~= nil)
          else
            any = true
          end
        end
      end
      if not any and watcher then
        watcher:close()
        watcher = nil
      end
    end)
  )
end

--- Output omp wrote in its host, relayed by hostd.lua.
---@param buf integer
---@param data string
function M.relay(buf, data)
  local c = consoles[buf]
  if not c or not alive(c) then
    return
  end
  local repaints = false
  if windows then
    -- The host relays each read of the pty as it comes, so a sequence can begin in the previous output.
    local tail = c.tail or ""
    local joined = tail .. data
    c.tail = joined:sub(-(#CLEAR_SCROLLBACK - 1))
    local clears = joined:find(CLEAR_SCROLLBACK, 1, true) ~= nil
    repaints = (tail:sub(-(#FULL_REPAINT - 1)) .. data):find(FULL_REPAINT, 1, true) ~= nil
    if clears or (c.held and repaints) then
      hold(c, REWRITE_QUIET, clears)
    elseif c.paused then
      resume(c, c.paused, data, repaints)
    end
  end
  if c.held then
    c.held.repainted = c.held.repainted or repaints
    c.held.parts[#c.held.parts + 1] = data
  else
    c.feed(data)
  end
end

--- omp exited in its host.
---@param buf integer
---@param code integer
function M.relay_exit(buf, code)
  local c = consoles[buf]
  if c then
    on_exit(buf, require("omp_term.host").take_exit(c.host) or code, true)
  end
end

--- Replay a running host's output, or join an older host through Collab if published.
---@param host OmpHost
---@param win integer? reuse this window while it exists
---@param on_open? fun(c: OmpConsole) called only if a console opens
---@return OmpConsole?
function M.reattach(host, win, on_open)
  ensure_autocmds()
  local rpc = require("omp_term.host").connect(host)
  if not rpc then
    vim.notify("omp: the detached session is no longer running", vim.log.levels.ERROR)
    return nil
  end
  local buf = vim.api.nvim_create_buf(true, false)
  local nudged = false
  local ok, state = pcall(function()
    local chan = vim.rpcrequest(rpc, "nvim_get_api_info")[1]
    local function claim()
      return vim.rpcrequest(
        rpc,
        "nvim_exec_lua",
        [[
        vim.o.termguicolors = true
        if type(_G.omp_term_attach) ~= "function" then
          return { legacy = true }
        end
        return _G.omp_term_attach(...)
      ]],
        { chan, buf }
      )
    end
    local result = claim()
    if type(result) == "table" and result.repaint then
      nudged = true
      vim.wait(1000, function()
        result = claim()
        return type(result) ~= "table" or not result.repaint
      end, 20)
    end
    return result
  end)
  if not ok or type(state) ~= "table" or type(state.segments) ~= "table" or #state.segments == 0 then
    pcall(vim.fn.chanclose, rpc)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if ok and type(state) == "table" and state.legacy == true then
      require("omp_term.attach").join_host(host, on_open)
      return nil
    end
    local reason = not ok and tostring(state) or type(state) == "table" and state.error or "invalid host reply"
    vim.notify("omp: cannot attach to this session: " .. tostring(reason), vim.log.levels.ERROR)
    return nil
  end
  local started_sec, started_usec = vim.uv.gettimeofday()
  local last = state.segments[#state.segments]
  local float, c
  -- The host is claimed now; closing the channel on any failure releases it.
  local done, err = pcall(function()
    local segments = state.segments
    -- A float cannot be larger than the editor; a segment written for a larger one replays clipped.
    local function fit(seg)
      return { width = math.min(seg[1], vim.o.columns), height = math.min(seg[2], vim.o.lines) }
    end
    -- Each segment replays at the size it was written for, in a hidden window that alone sizes the terminal.
    float = vim.api.nvim_open_win(
      buf,
      false,
      vim.tbl_extend("force", fit(segments[1]), {
        relative = "editor",
        row = 0,
        col = 0,
        hide = true,
        focusable = false,
        noautocmd = true,
        style = "minimal",
      })
    )
    -- Query replies are synchronous, except those queued behind a TermRequest autocmd.
    -- Suppress both without injecting bytes into the terminal parser at the replay boundary.
    local muted, deferred = false, 0
    vim.api.nvim_create_autocmd("TermRequest", {
      buffer = buf,
      callback = function()
        deferred = deferred + 1
        vim.schedule(function()
          deferred = deferred - 1
        end)
      end,
    })
    local term = vim.api.nvim_open_term(buf, {
      force_crlf = false,
      on_input = function(_, _, _, data)
        if not muted and deferred == 0 and data ~= "" then
          pcall(vim.rpcnotify, rpc, "nvim_exec_lua", "return _G.omp_term_send(...)", { data })
        end
      end,
    })
    local function feed(data)
      muted = true
      vim.api.nvim_chan_send(term, data)
      muted = false
    end
    for _, seg in ipairs(segments) do
      vim.api.nvim_win_set_config(float, fit(seg))
      feed(seg[3])
    end
    c = {
      buf = buf,
      job = term,
      cwd = host.cwd,
      cmd = host.cmd,
      profile = host.profile,
      terminal_id = host.terminal_id,
      host = host,
      rpc = rpc,
      started_sec = started_sec,
      started_usec = started_usec,
      feed = feed,
      size = { last[1], last[2] },
      gutters = {},
    }
    -- Like `term://` names, minus the scheme Neovim would start a new process for on `:edit`.
    pcall(vim.api.nvim_buf_set_name, buf, ("omp://%s//%s"):format(host.cwd, host.id))
    open_window(buf, win)
  end)
  if float and vim.api.nvim_win_is_valid(float) then
    vim.api.nvim_win_close(float, true)
  end
  if not done then
    pcall(vim.fn.chanclose, rpc)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.notify("omp: cannot show this session: " .. tostring(err), vim.log.levels.ERROR)
    return nil
  end
  register(c)
  -- The output so far may end in the middle of a rewrite.
  if windows and last[3] ~= "" then
    hold(c, nudged and REWRITE_START or REWRITE_QUIET, nudged)
  end
  watch()
  if on_open then
    on_open(c)
  end
  return c
end

--- Close the console but leave omp running in its host. Only persistent consoles can detach.
---@param c OmpConsole
---@return boolean
function M.detach(c)
  if not c.host or not alive(c) then
    return false
  end
  c.detached = true
  on_exit(c.buf, 0, false)
  return true
end

--- Scroll the console window to the end of the output. Splitting or closing the prompt resizes the
--- window, which otherwise leaves a Normal-mode view at the top of the scrollback.
---@param c OmpConsole
function M.follow(c)
  local function go()
    local win = alive(c) and M.win_of(c.buf)
    if win then
      vim.api.nvim_win_call(win, function()
        vim.cmd("normal! G")
        -- Neovim does not update the cursor's row in a window without focus, and keeps that row when closing the
        -- prompt makes the window taller. Asking for it updates it.
        vim.fn.winline()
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
    -- Straight to omp's terminal in the host, like the replies and keys typed in the console.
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
