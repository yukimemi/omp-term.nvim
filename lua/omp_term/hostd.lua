-- Runs inside the headless Neovim spawned by omp_term.host. It owns omp's pseudo terminal and relays the raw output
-- to every attached console, which renders it in a terminal buffer of its own (see console.lua). The output is also
-- kept for replay when a console attaches. It quits when omp does. Configuration arrives in $OMP_TERM_HOST.
local spec = vim.json.decode(vim.env.OMP_TERM_HOST)
local api, fn = vim.api, vim.fn

-- Replaying costs about 0.1 s per MiB in the console, so older output is dropped past this size.
local LOG_LIMIT = 4 * 1024 * 1024
-- The start of the output sets terminal modes (keyboard protocol, bracketed paste) that a trimmed replay still needs.
local HEAD_LIMIT = 16 * 1024

-- Output is logged in segments, one per terminal size: ConPTY repaints with absolute cursor positions, so a segment
-- only replays correctly at the size it was written for.
---@type { w: integer, h: integer, parts: string[], bytes: integer }[]
local segs = { { w = spec.width, h = spec.height, parts = {}, bytes = 0 } }
local total = 0
---@type { w: integer, h: integer, data: string }?
local head
-- RPC channel of each attached console -> its buffer number there.
---@type table<integer, integer>
local clients = {}
-- Output that no console has seen yet. Replies to the queries in it are still owed to omp.
local seen = false

local function notify(chan, method, ...)
  if
    not pcall(vim.rpcnotify, chan, "nvim_exec_lua", "return require('omp_term.console')." .. method .. "(...)", {
      clients[chan],
      ...,
    })
  then
    clients[chan] = nil
  end
end

local function join(seg)
  if #seg.parts > 1 then
    seg.parts = { table.concat(seg.parts) }
  end
  return seg.parts[1] or ""
end

local function trim()
  if total <= LOG_LIMIT then
    return
  end
  local first = segs[1]
  if not head then
    local data = join(first)
    local cut = data:find("\n", HEAD_LIMIT, true) or math.min(#data, HEAD_LIMIT)
    head = { w = first.w, h = first.h, data = data:sub(1, cut) }
  end
  -- Trim to half the limit, so this does not run again for every chunk.
  local excess = total - LOG_LIMIT / 2
  while excess > 0 and #segs > 1 and segs[1].bytes <= excess do
    excess = excess - segs[1].bytes
    total = total - table.remove(segs, 1).bytes
  end
  if excess > 0 then
    local seg = segs[1]
    local data = join(seg)
    local cut = data:find("\n", excess, true) or #data
    data = data:sub(cut + 1)
    total = total - (seg.bytes - #data)
    seg.parts, seg.bytes = { data }, #data
  end
end

local ok, job = pcall(fn.jobstart, spec.cmd, {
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
    total = total + #s
    trim()
    for chan in pairs(clients) do
      notify(chan, "relay", s)
    end
  end,
  on_exit = function(_, code)
    fn.writefile({ tostring(code) }, spec.exit_file)
    os.remove(spec.info_file)
    for chan in pairs(clients) do
      notify(chan, "relay_exit", code)
    end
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
---@return { fresh: boolean, segments: { [1]: integer, [2]: integer, [3]: string }[] }
_G.omp_term_attach = function(chan, buf)
  clients[chan] = buf
  local out = {}
  if head then
    out[1] = { head.w, head.h, head.data }
  end
  for _, seg in ipairs(segs) do
    out[#out + 1] = { seg.w, seg.h, join(seg) }
  end
  local fresh = not seen
  seen = true
  return { fresh = fresh, segments = out }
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
