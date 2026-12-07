-- Runs inside the headless Neovim spawned by omp_term.host. It owns omp's pseudo terminal and relays the raw output
-- to the attached console, which renders it in a terminal buffer of its own. The host renders all output as
-- well, so terminal query replies never depend on an attached console. It quits when omp does.
local spec = vim.json.decode(vim.env.OMP_TERM_HOST)
local api, fn = vim.api, vim.fn

-- Output is logged in segments, one per terminal size: ConPTY repaints with absolute cursor positions, so a segment
-- only replays correctly at the size it was written for.
---@type { w: integer, h: integer, parts: string[], bytes: integer }[]
local segs = { { w = spec.width, h = spec.height, parts = {}, bytes = 0 } }
-- Only one console can own the PTY dimensions at a time.
local client, client_buf
local job

local function attached()
  if client and next(api.nvim_get_chan_info(client)) == nil then
    client, client_buf = nil, nil
  end
  return client ~= nil
end

local function notify(method, ...)
  if
    attached()
    and not pcall(vim.rpcnotify, client, "nvim_exec_lua", "return require('omp_term.console')." .. method .. "(...)", {
      client_buf,
      ...,
    })
  then
    client, client_buf = nil, nil
  end
end

local function join(seg)
  if #seg.parts > 1 then
    seg.parts = { table.concat(seg.parts) }
  end
  return seg.parts[1] or ""
end

-- Keep the complete stream: neither a byte offset nor a newline is a terminal state checkpoint.
-- A float cannot size a terminal beyond the headless editor's grid.
local function fit(w, h)
  vim.o.columns = math.max(vim.o.columns, w)
  vim.o.lines = math.max(vim.o.lines, h + 2)
end
fit(spec.width, spec.height)
local buf = api.nvim_create_buf(false, true)
local win = api.nvim_open_win(buf, false, {
  relative = "editor",
  row = 0,
  col = 0,
  width = spec.width,
  height = spec.height,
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

local ok
ok, job = pcall(fn.jobstart, spec.cmd, {
  pty = true,
  width = spec.width,
  height = spec.height,
  cwd = spec.cwd,
  -- What the consoles' terminal emulator supports; `term = true` would set TERM, a bare pty does not.
  env = { TERM = "xterm-256color", COLORTERM = "truecolor" },
  on_stdout = function(_, data)
    local s = table.concat(data, "\n")
    if s == "" then
      return
    end
    local seg = segs[#segs]
    seg.parts[#seg.parts + 1] = s
    seg.bytes = seg.bytes + #s
    notify("relay", s)
    api.nvim_chan_send(term, s)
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

--- Register a console and hand it the output so far. The reply precedes any `relay` notification on the channel.
---@param chan integer the console's RPC channel, as seen here
---@param buf integer the console's buffer in its Neovim
---@return { segments: { [1]: integer, [2]: integer, [3]: string }[]?, error: string? }
_G.omp_term_attach = function(chan, buf)
  if attached() then
    return { error = "session is already attached" }
  end
  client, client_buf = chan, buf
  local out = {}
  for _, seg in ipairs(segs) do
    out[#out + 1] = { seg.w, seg.h, join(seg) }
  end
  return { segments = out }
end

_G.omp_term_send = function(data)
  return fn.chansend(job, data)
end

_G.omp_term_resize = function(w, h)
  local last = segs[#segs]
  if last.w == w and last.h == h then
    return
  end
  if last.bytes == 0 then
    last.w, last.h = w, h
  else
    segs[#segs + 1] = { w = w, h = h, parts = {}, bytes = 0 }
  end
  fit(w, h)
  api.nvim_win_set_config(win, { width = w, height = h })
  fn.jobresize(job, w, h)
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
    terminal_id = terminal_id,
    exit_file = spec.exit_file,
    started = os.time(),
  }),
}, tmp)
os.rename(tmp, spec.info_file)
