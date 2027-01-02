-- Runs inside the headless Neovim spawned by omp_term.host. It owns omp's pseudo terminal and relays the raw output
-- to the attached console, which renders it in a terminal buffer of its own (see console.lua). The host renders the
-- output as well, so omp's terminal queries are answered even while no console is attached. The output is kept for
-- replay when a console attaches. It quits when omp does. Configuration arrives in $OMP_TERM_HOST.
local spec = vim.json.decode(vim.env.OMP_TERM_HOST)
local api, fn = vim.api, vim.fn

-- The headless host does not load the user's UI settings.
vim.o.termguicolors = true

-- Replaying costs about 0.1 s per MiB in the console, so older output is dropped past this size.
local LOG_LIMIT = 4 * 1024 * 1024
-- Changing the size makes ConPTY repaint the screen; the nudge after trimming is undone after this delay (ms).
local REPAINT_DELAY = 100
local CLEAR_ALL = "\27[2J\27[3J"
-- DEC private modes that switch to the alternate screen.
local ALTERNATE_SCREEN = { ["47"] = true, ["1047"] = true, ["1049"] = true }

-- Output is logged in segments, one per terminal size: ConPTY repaints with absolute cursor positions, so a segment
-- only replays correctly at the size it was written for.
---@type { w: integer, h: integer, parts: string[], bytes: integer }[]
local segs = { { w = spec.width, h = spec.height, parts = {}, bytes = 0 } }
local total = 0
-- Terminal modes in force where the kept output starts. The dropped output set them; a replay sets them again.
local base = { decset = {}, order = {}, kitty = {} }
local trimmed = false
local repaint_needed, repainting = false, false
local width, height = spec.width, spec.height
local job

-- The one attached console: its RPC channel here and its buffer number there. A second editor would fight over the
-- terminal size, so it is turned away.
local client, client_buf

local function attached()
  if client and next(api.nvim_get_chan_info(client)) == nil then
    client, client_buf = nil, nil
  end
  return client ~= nil
end

local function notify(method, ...)
  if not attached() then
    return
  end
  local code = "return require('omp_term.console')." .. method .. "(...)"
  if not pcall(vim.rpcnotify, client, "nvim_exec_lua", code, { client_buf, ... }) then
    client, client_buf = nil, nil
  end
end

-- The host's own terminal answers the queries. A float cannot be larger than the (headless) editor grid.
local function fit(w, h)
  vim.o.columns = math.max(vim.o.columns, w)
  vim.o.lines = math.max(vim.o.lines, h + 2)
end
fit(width, height)
local buf = api.nvim_create_buf(false, true)
local win = api.nvim_open_win(buf, false, {
  relative = "editor",
  row = 0,
  col = 0,
  width = width,
  height = height,
  hide = true,
  focusable = false,
  style = "minimal",
})
local term = api.nvim_open_term(buf, {
  force_crlf = false,
  on_input = function(_, _, _, data)
    if job then
      fn.chansend(job, data)
    end
  end,
})

local function resize(w, h)
  width, height = w, h
  local last = segs[#segs]
  if last.bytes == 0 then
    last.w, last.h = w, h
  elseif last.w ~= w or last.h ~= h then
    segs[#segs + 1] = { w = w, h = h, parts = {}, bytes = 0 }
  end
  fit(w, h)
  api.nvim_win_set_config(win, { width = w, height = h })
  fn.jobresize(job, w, h)
end

local function join(seg)
  if #seg.parts > 1 then
    seg.parts = { table.concat(seg.parts) }
  end
  return seg.parts[1] or ""
end

--- Track the modes `data` sets: DEC private modes (alternate screen, bracketed paste, mouse, focus events…), the
--- kitty keyboard protocol's flag stack, and the terminal title.
local function apply(state, data)
  for title in data:gmatch("\27%][02];([^\7\27]*)") do
    state.title = title
  end
  for params, final in data:gmatch("\27%[%?([%d;]*)([hl])") do
    for p in params:gmatch("%d+") do
      if state.decset[p] == nil then
        state.order[#state.order + 1] = p
      end
      state.decset[p] = final
    end
  end
  -- The scroll margins: the last DECSTBM, or "" after a reset (DECSTR, RIS), which scrolls the whole screen again.
  local last = 0
  for at, params in data:gmatch("()\27%[([%d;]*)r") do
    last, state.margins = at, params
  end
  for _, reset in ipairs({ "()\27c", "()\27%[!p" }) do
    for at in data:gmatch(reset) do
      if at > last then
        last, state.margins = at, ""
      end
    end
  end
  for op, args in data:gmatch("\27%[([<>=])([%d;]*)u") do
    local n = tonumber(args:match("^%d+"))
    if op == ">" then
      table.insert(state.kitty, n or 0)
    elseif op == "<" then
      for _ = 1, n or 1 do
        table.remove(state.kitty)
      end
    elseif #state.kitty > 0 then
      state.kitty[#state.kitty] = n or 0
    end
  end
end

local function modes(state)
  local out = {}
  if state.title then
    out[1] = "\27]2;" .. state.title .. "\27\\"
  end
  for _, p in ipairs(state.order) do
    out[#out + 1] = "\27[?" .. p .. state.decset[p]
  end
  for _, flags in ipairs(state.kitty) do
    out[#out + 1] = "\27[>" .. flags .. "u"
  end
  return table.concat(out)
end

--- Drop the oldest segment, except for the modes it set.
local function drop_segment()
  local seg = table.remove(segs, 1)
  apply(base, join(seg))
  total = total - seg.bytes
  trimmed = true
end

--- Drop the first `cut` bytes of the oldest segment, except for the modes they set.
local function drop_bytes(cut)
  local seg = segs[1]
  local data = join(seg)
  apply(base, data:sub(1, cut))
  data = data:sub(cut + 1)
  total = total - cut
  seg.parts, seg.bytes = { data }, #data
  trimmed = true
end

--- Drop the output before the last time the screen and the scrollback were cleared: none of it shows any more.
--- omp does so whenever it writes its whole transcript again, for example after a resize.
local function drop_cleared()
  for i = #segs, 1, -1 do
    local data = join(segs[i])
    local at
    local from = data:find(CLEAR_ALL, 1, true)
    while from do
      at = from
      from = data:find(CLEAR_ALL, from + #CLEAR_ALL, true)
    end
    if at then
      for _ = 2, i do
        drop_segment()
      end
      if at > 1 then
        drop_bytes(at - 1)
      end
      repaint_needed = false
      return
    end
  end
end

--- Drop the oldest output. A detached repaint is needed before replaying a log that starts mid-screen.
local function trim()
  if total <= LOG_LIMIT then
    return
  end
  drop_cleared()
  if total <= LOG_LIMIT then
    return
  end
  -- Trim to half the limit, so this does not run again for every chunk.
  local excess = total - LOG_LIMIT / 2
  while excess > 0 and #segs > 1 and segs[1].bytes <= excess do
    excess = excess - segs[1].bytes
    drop_segment()
  end
  if excess > 0 then
    drop_bytes(join(segs[1]):find("\n", excess, true) or segs[1].bytes)
  end
  repaint_needed = true
end

--- Whether scroll margins `m` (DECSTBM parameters, nil if never set) let a line feed scroll every row of a screen `h`
--- rows high.
---@param m string?
---@param h integer
---@return boolean
local function full_region(m, h)
  local top, bottom = (m or ""):match("^(%d*);?(%d*)$")
  if not top then
    return false
  end
  top, bottom = tonumber(top) or 0, tonumber(bottom) or 0
  return top <= 1 and (bottom == 0 or bottom >= h)
end

--- Whether the kept output replaces whatever was on the screen before it: an unbroken run of lines twice as long as the
--- screen is high first moves to the last row and then scrolls everything older away. What is left of a rewrite longer
--- than the log does that, and asking omp for another one would only fill the log again. Inside scroll margins, lines
--- leave the rows outside them alone, so they do not count.
---@return boolean
local function replaces_screen()
  local alternate = false
  for mode in pairs(ALTERNATE_SCREEN) do
    alternate = alternate or base.decset[mode] == "h"
  end
  local margins = base.margins
  for _, seg in ipairs(segs) do
    -- Colors, erasing in a row, moving right, and these two modes do not leave the run.
    local data = join(seg):gsub("\27%[[%d;:]*[mKXC]", ""):gsub("\27%[%?25[hl]", ""):gsub("\27%[%?2004[hl]", "")
    for at, run in data:gmatch("()([^\27]+)") do
      -- Only a run after an ESC starts with an escape sequence; the log itself may start with plain text.
      local escaped = at > 1
      local switched, final = run:match("^%[%?([%d;]*)([hl])")
      for mode in (escaped and switched or ""):gmatch("%d+") do
        if ALTERNATE_SCREEN[mode] then
          alternate = final == "h"
        end
      end
      local params = escaped and run:match("^%[([%d;]*)r")
      if params then
        margins = params
      elseif escaped and (run:sub(1, 1) == "c" or run:sub(1, 3) == "[!p") then
        margins = ""
      end
      if not alternate and full_region(margins, seg.h) and select(2, run:gsub("\n", "")) >= 2 * seg.h then
        return true
      end
    end
  end
  return false
end

local function repaint()
  repaint_needed = false
  if height > 1 then
    repainting = true
    local w, h = width, height
    resize(w, h - 1)
    vim.defer_fn(function()
      resize(w, h)
      repainting = false
    end, REPAINT_DELAY)
  end
end

local ok
ok, job = pcall(fn.jobstart, spec.cmd, {
  pty = true,
  width = width,
  height = height,
  cwd = spec.cwd,
  -- What the terminal emulators support; `term = true` would set TERM, a bare pty does not.
  env = { TERM = "xterm-256color", COLORTERM = "truecolor" },
  on_stdout = function(_, data)
    local s = table.concat(data, "\n")
    if s == "" then
      return
    end
    local seg = segs[#segs]
    seg.parts[#seg.parts + 1] = s
    seg.bytes = seg.bytes + #s
    total = total + #s
    api.nvim_chan_send(term, s)
    notify("relay", s)
    trim()
  end,
  on_exit = function(_, code)
    fn.writefile({ tostring(code) }, spec.exit_file)
    os.remove(spec.info_file)
    notify("relay_exit", code)
    vim.schedule(function()
      vim.cmd("qa!")
    end)
  end,
})
if not ok or job <= 0 then
  fn.writefile({ "1" }, spec.exit_file)
  vim.cmd("cquit")
  return
end

local terminal_id = spec.terminal_id
if not terminal_id then
  local pty = api.nvim_get_chan_info(job).pty
  if type(pty) == "string" and pty:sub(1, 5) == "/dev/" then
    terminal_id = (pty:sub(6):gsub("/", "-"))
  end
end

--- Claim the session and hand over the output so far. The reply precedes any `relay` notification on the channel.
---@param chan integer the console's RPC channel, as seen here
---@param console_buf integer the console's buffer in its Neovim
---@return { error: string?, repaint: boolean?, segments: { [1]: integer, [2]: integer, [3]: string }[]? }
_G.omp_term_attach = function(chan, console_buf)
  if attached() then
    return { error = "the session is shown in another editor" }
  end
  drop_cleared()
  if repaint_needed and replaces_screen() then
    repaint_needed = false
  end
  -- Never change the PTY size behind a console's back, or attach during the temporary size change.
  if not repainting and repaint_needed then
    repaint()
  end
  if repainting then
    return { repaint = true, error = "the session is repainting" }
  end
  client, client_buf = chan, console_buf
  local out = {}
  if trimmed then
    out[1] = { segs[1].w, segs[1].h, modes(base) }
  end
  for _, seg in ipairs(segs) do
    out[#out + 1] = { seg.w, seg.h, join(seg) }
  end
  return { segments = out }
end

_G.omp_term_send = function(data)
  return fn.chansend(job, data)
end

_G.omp_term_resize = function(w, h)
  if width ~= w or height ~= h then
    resize(w, h)
  end
end

local tmp = spec.info_file .. ".tmp"
fn.writefile({
  vim.json.encode({
    id = spec.id,
    pipe = spec.pipe,
    pid = fn.getpid(),
    omp_pid = fn.jobpid(job),
    cwd = spec.cwd,
    cmd = spec.cmd,
    profile = spec.profile,
    terminal_id = terminal_id,
    exit_file = spec.exit_file,
    started = os.time(),
  }),
}, tmp)
os.rename(tmp, spec.info_file)
