-- Runs inside the headless Neovim spawned by omp_term.host. It owns omp's pseudo terminal and relays the raw output
-- to the attached console, which renders it in a terminal buffer of its own. The host renders all output as
-- well, so terminal query replies never depend on an attached console. It quits when omp does.
local spec = vim.json.decode(vim.env.OMP_TERM_HOST)
local api, fn = vim.api, vim.fn

-- A byte offset in the raw stream is not a terminal state checkpoint. Spool the complete stream to a temporary
-- file, with bounded records carrying the terminal size. This keeps the host and each replay RPC bounded.
local CHUNK = 256 * 1024
local journal, journal_error = io.tmpfile()
local written, replay_offset = 0, nil
local width, height = spec.width, spec.height

local function record(data)
  if not journal then
    return
  end
  local pos = 1
  repeat
    local part = data:sub(pos, pos + CHUNK - 1)
    local header = ("%d %d %d\n"):format(width, height, #part)
    local ok, err = journal:seek("set", written)
    if ok then
      ok, err = journal:write(header, part)
    end
    if ok then
      ok, err = journal:flush()
    end
    if not ok then
      journal_error = err
      journal:close()
      journal = nil
      return
    end
    written = written + #header + #part
    pos = pos + #part
  until pos > #data
end
record("")
if not journal then
  fn.writefile({ "1" }, spec.exit_file)
  vim.cmd("cquit")
  return
end
-- Only one console can own the PTY dimensions at a time.
local client, client_buf
local job

local function attached()
  if client and next(api.nvim_get_chan_info(client)) == nil then
    client, client_buf, replay_offset = nil, nil, nil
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

-- A float cannot size a terminal beyond the headless editor's grid.
-- Keep the embedded terminal at the PTY size for accurate query responses.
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
    record(s)
    if not replay_offset then
      notify("relay", s)
    end
    api.nvim_chan_send(term, s)
  end,
  on_exit = function(_, code)
    fn.writefile({ tostring(code) }, spec.exit_file)
    os.remove(spec.info_file)
    if journal then
      journal:close()
    end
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

--- Claim the session and start incremental replay. Live output is withheld until the reader catches up.
_G.omp_term_attach = function(chan, buf)
  if attached() then
    return { error = "session is already attached" }
  end
  if not journal then
    return { error = "terminal replay unavailable: " .. tostring(journal_error) }
  end
  client, client_buf, replay_offset = chan, buf, 0
  return { replay = true, width = spec.width, height = spec.height }
end

_G.omp_term_replay = function()
  if not journal then
    return { error = "terminal replay unavailable: " .. tostring(journal_error) }
  end
  if replay_offset == written then
    replay_offset = nil
    return { done = true }
  end
  assert(journal:seek("set", replay_offset))
  local header = assert(journal:read("*l"))
  local w, h, n = header:match("^(%d+) (%d+) (%d+)$")
  n = tonumber(n)
  local data = n == 0 and "" or assert(journal:read(n))
  assert(#data == n, "incomplete terminal journal record")
  replay_offset = replay_offset + #header + 1 + n
  return { width = tonumber(w), height = tonumber(h), data = data }
end

_G.omp_term_send = function(data)
  return fn.chansend(job, data)
end

_G.omp_term_resize = function(w, h)
  if width == w and height == h then
    return
  end
  width, height = w, h
  record("")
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
