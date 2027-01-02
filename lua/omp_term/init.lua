local M = {}
local DEFAULT_POLL_INTERVAL = 10000

---@class OmpTermConfig
---@field exe string? omp executable; default `omp` (`omp.exe` is preferred on Windows over the `omp.cmd` wrapper)
---@field opener string window command that creates the console window
---@field prompt_height integer height of the prompt split below the console
---@field submit_delay integer ms between the pasted text and the Enter that submits it
---@field bracketed_paste boolean wrap sent text in bracketed paste so newlines do not submit early
---@field checktime boolean run :checktime when focus returns, so files omp edited are reloaded
---@field neovide_redraw boolean request an extra screen redraw when a visible console updates in Neovide
---@field keymaps boolean define the buffer-local keymaps
---@field interrupt_key string key notation sent to omp by `<C-c>` in the prompt; match omp's `app.interrupt` (default Esc)
---@field terminal_normal string? extra Terminal-mode key that leaves to Normal mode, e.g. "<Esc><Esc>" (default: only <C-\\><C-n>)
---@field ghost_rail string glyph that starts every row of omp's composer; locates the prediction on screen
---@field ghost_ignore string[] Lua patterns; a composer row matching one is a hint, not text (e.g. the thinking-effort hint)
---@field repo_root string|string[]|nil directory (or directories) scanned for git repos by `:OmpRepo`, e.g. "~/src"
---@field repo_depth integer how many directory levels below `repo_root` are searched for `.git`
---@field sessions_width integer width of the session sidebar
---@field sessions_dir string? override directory scanned for saved omp sessions
---@field sessions_limit integer maximum number of saved sessions in the sidebar
---@field sessions_poll_interval integer positive Collab polling interval in milliseconds (default 10000)
---@field notify boolean notify when a published session starts waiting for input or finishes its turn
---@field notify_timeout { input: integer?, finished: integer? } ms passed to `vim.notify` as `timeout`; unset leaves it to the notifier
---@field deck boolean discover same-user omp-deck listeners on this machine
---@field deck_url string? trusted omp-deck HTTP(S) base URL; overrides local discovery
---@field magi boolean discover Magi web chats from the active local MAGI_HOME
---@field magi_url string? trusted Magi web HTTP(S) base URL; overrides local discovery
---@field persistent boolean run omp in a headless Neovim that outlives this one, so a console can be detached and reattached
M.config = {
  exe = nil,
  opener = "botright vsplit",
  prompt_height = 6,
  submit_delay = 30,
  bracketed_paste = true,
  checktime = true,
  neovide_redraw = false,
  keymaps = true,
  interrupt_key = "<Esc>",
  terminal_normal = nil,
  ghost_rail = "▎",
  ghost_ignore = { "to change thinking effort" },
  repo_root = nil,
  repo_depth = 4,
  sessions_width = 40,
  sessions_dir = nil,
  sessions_limit = 100,
  sessions_poll_interval = DEFAULT_POLL_INTERVAL,
  notify = false,
  notify_timeout = {},
  deck = false,
  deck_url = nil,
  magi = false,
  magi_url = nil,
  persistent = false,
}

---@param opts OmpTermConfig?
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  local interval = M.config.sessions_poll_interval
  if type(interval) ~= "number" or interval <= 0 or interval % 1 ~= 0 then
    M.config.sessions_poll_interval = DEFAULT_POLL_INTERVAL
    vim.notify(
      "omp: sessions_poll_interval must be a positive integer in milliseconds; using 10000",
      vim.log.levels.WARN
    )
  end
  if type(M.config.notify_timeout) ~= "table" then
    M.config.notify_timeout = {}
    vim.notify(
      "omp: notify_timeout must be a table such as { input = 15000, finished = 8000 }; ignoring it",
      vim.log.levels.WARN
    )
  end
  if M.config.notify == true then
    vim.schedule(function()
      require("omp_term.sidebar").watch()
    end)
  end
end

local function run_opener()
  local sidebar = package.loaded["omp_term.sidebar"]
  if sidebar then
    sidebar.open_content(M.config.opener)
  else
    vim.cmd(M.config.opener)
  end
end

function M.open_window()
  local leave_prompt = require("omp_term.chat_buffer").leave_prompt
  leave_prompt()
  local ok, err = pcall(run_opener)
  -- `wincmd p | enew` goes back to a prompt whose previous window was its console and fails on 'winfixbuf' there:
  -- the window it wanted is the prompt's transcript.
  if not ok and not (vim.b.omp_prompt_for and tostring(err):find("E1513", 1, true)) then
    error(err, 0)
  end
  -- An opener such as `wincmd p` goes straight back to the prompt.
  leave_prompt()
end

---@return string
function M.exe()
  if M.config.exe then
    return M.config.exe
  end
  if vim.fn.has("win32") == 1 then
    local p = vim.fn.exepath("omp.exe")
    if p ~= "" then
      return p
    end
  end
  return "omp"
end

--- Open the console, or focus the existing one when no arguments are given.
---@param args string[] extra arguments for omp
---@param force boolean? always start a new omp
---@param cwd string? directory to start omp in; implies a new omp
function M.open(args, force, cwd)
  local console = require("omp_term.console")
  local c = console.current()
  if c and not force and not cwd and #args == 0 then
    console.focus(c)
    return c
  end
  return console.open({ M.exe(), unpack(args) }, cwd)
end

--- Collect git repositories below `dir`. A directory holding `.git` is a repo and is not descended into.
---@param dir string
---@param depth integer levels still allowed below `dir`
---@param out string[]
local function scan(dir, depth, out)
  if vim.uv.fs_stat(dir .. "/.git") then
    out[#out + 1] = dir
    return
  end
  if depth <= 0 then
    return
  end
  local handle = vim.uv.fs_scandir(dir)
  if not handle then
    return
  end
  while true do
    local name, kind = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "directory" and name:sub(1, 1) ~= "." then
      scan(dir .. "/" .. name, depth - 1, out)
    end
  end
end

--- Git repositories found below `repo_root`, sorted.
---@return string[]
function M.repos()
  local roots = M.config.repo_root
  if type(roots) == "string" then
    roots = { roots }
  end
  local out = {}
  for _, root in ipairs(roots or {}) do
    scan(vim.fs.normalize(root), M.config.repo_depth, out)
  end
  table.sort(out)
  return out
end

--- Pick a repository below `repo_root` and start a new omp there.
---@param args string[] extra arguments for omp
function M.open_in_repo(args)
  if not M.config.repo_root then
    vim.notify("omp: set `repo_root` in setup() to use :OmpRepo", vim.log.levels.ERROR)
    return
  end
  local repos = M.repos()
  if #repos == 0 then
    vim.notify("omp: no git repositories found under " .. vim.inspect(M.config.repo_root), vim.log.levels.WARN)
    return
  end
  vim.ui.select(repos, {
    prompt = "omp repo:",
    format_item = function(path)
      return vim.fn.fnamemodify(path, ":~")
    end,
  }, function(path)
    if path then
      M.open(args, true, path)
    end
  end)
end

function M.toggle()
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    return M.open({})
  end
  local win = console.win_of(c.buf)
  if win then
    local pw = console.prompt_win(c)
    if pw then
      vim.api.nvim_win_close(pw, true)
    end
    vim.api.nvim_win_close(win, true)
  else
    console.focus(c)
  end
end

--- Open the prompt split of the current console.
function M.prompt()
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    return vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
  end
  require("omp_term.prompt").open(c)
end

--- Open a read-only plain-text snapshot of the complete terminal scrollback.
function M.history()
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    return vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
  end
  local lines = vim.api.nvim_buf_get_lines(c.buf, 0, -1, false)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "omp-history://" .. c.buf .. "/" .. buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  vim.b[buf].omp_console = c.buf
  if M.config.keymaps then
    vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, desc = "omp: close history" })
  end
  local win = vim.api.nvim_open_win(buf, true, { split = "below", win = 0 })
  vim.api.nvim_win_set_cursor(win, { #lines, 0 })
end

--- Reference a file (optionally a line range) in the prompt as `@path:l1-l2`.
---@param range { [1]: integer, [2]: integer }? 1-based inclusive lines
---@param text string? extra text appended after the reference
function M.send(range, text)
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    return vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
  end
  local buf = vim.api.nvim_get_current_buf()
  local path = vim.api.nvim_buf_get_name(buf)
  -- omp reads the file from disk, so unsaved and special buffers go through a snapshot.
  if path == "" or vim.bo[buf].buftype ~= "" or vim.bo[buf].modified then
    local ext = vim.fn.fnamemodify(path, ":e")
    local tmp = vim.fn.tempname() .. (ext ~= "" and "." .. ext or "")
    vim.fn.writefile(vim.api.nvim_buf_get_lines(buf, 0, -1, false), tmp)
    path = tmp
  end
  path = vim.fs.normalize(path)
  local rel = vim.fs.relpath(vim.fs.normalize(c.cwd), path) or path
  local ref = "@" .. rel
  if range then
    ref = ref .. (":%d-%d"):format(range[1], range[2])
  end
  require("omp_term.prompt").append(c, ref .. (text and text ~= "" and (" " .. text) or " "))
end

--- Pick a console and focus it, reopening its window if it is hidden.
function M.switch()
  local console = require("omp_term.console")
  local list = console.list()
  if #list == 0 then
    return vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
  end
  if #list == 1 then
    return console.focus(list[1])
  end
  vim.ui.select(list, {
    prompt = "omp console",
    format_item = function(c)
      local title = vim.b[c.buf].term_title
      local what = (title and title ~= "") and title or table.concat(c.cmd, " ", 2)
      return ("[%s] %s  %s"):format(console.win_of(c.buf) and "shown" or "hidden", what, c.cwd)
    end,
  }, function(c)
    if c and vim.api.nvim_buf_is_valid(c.buf) then
      console.focus(c)
    end
  end)
end

function M.sessions()
  require("omp_term.sidebar").toggle()
end

--- Jump to the next session waiting for input, else to one that finished since you last looked at it.
function M.next()
  require("omp_term.sidebar").next_waiting()
end

--- Copy the prediction (ghost text) shown in omp's composer into the prompt, without accepting it in omp.
---@return string? text the prediction, or nil when none is shown
function M.ghost()
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
    return nil
  end
  local text = require("omp_term.ghost").read(c)
  if not text then
    vim.notify("omp: no ghost text found (check `ghost_rail`)", vim.log.levels.INFO)
    return nil
  end
  require("omp_term.prompt").append(c, text)
  return text
end

--- Close the current console but keep omp running in its host. Needs `persistent = true`.
function M.detach()
  local console = require("omp_term.console")
  local c = console.current()
  if not c then
    return vim.notify("omp: no console; run :Omp first", vim.log.levels.WARN)
  end
  if not c.host then
    return vim.notify("omp: this console is not persistent; set `persistent = true` to detach", vim.log.levels.WARN)
  end
  console.detach(c)
end

--- Pick a detached omp session and show it in a console.
function M.reattach()
  local console = require("omp_term.console")
  local shown = {}
  for _, c in ipairs(console.list()) do
    if c.host then
      shown[c.host.id] = true
    end
  end
  local hosts = vim.tbl_filter(function(h)
    return not shown[h.id]
  end, require("omp_term.host").list())
  if #hosts == 0 then
    return vim.notify("omp: no detached session", vim.log.levels.WARN)
  end
  if #hosts == 1 then
    return console.reattach(hosts[1])
  end
  vim.ui.select(hosts, {
    prompt = "Reattach omp session",
    format_item = function(h)
      local sessions = require("omp_term.sessions")
      local ok, s = pcall(function()
        return h.terminal_id and sessions.active({ cmd = h.cmd, terminal_id = h.terminal_id }) or nil
      end)
      return ("%s  %s"):format(ok and s and s.name or table.concat(h.cmd, " ", 2), h.cwd)
    end,
  }, function(h)
    if h then
      console.reattach(h)
    end
  end)
end

function M.attach()
  require("omp_term.attach").attach()
end

--- Remember the running sessions, so `restore` can reopen them after a reboot.
function M.save()
  require("omp_term.snapshot").save()
end

--- Reopen the sessions remembered by `save`.
---@param continue boolean? also continue the turn each session was in when it stopped
function M.restore(continue)
  require("omp_term.snapshot").restore(continue)
end

return M
