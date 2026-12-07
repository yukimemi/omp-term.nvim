-- Runs inside the headless Neovim spawned by omp_term.host: owns omp's terminal and serves it to any
-- `nvim --server <pipe> --remote-ui`. It quits when omp does. Configuration arrives in $OMP_TERM_HOST.
local spec = vim.json.decode(vim.env.OMP_TERM_HOST)
local api, fn = vim.api, vim.fn

vim.o.laststatus = 0
vim.o.showmode = false
vim.o.ruler = false
vim.o.cmdheight = 0
-- The host has no UI when omp starts. Advertise RGB support before creating its terminal.
vim.o.termguicolors = true

local ok, job = pcall(fn.jobstart, spec.cmd, {
  term = true,
  cwd = spec.cwd,
  on_exit = function(_, code)
    fn.writefile({ tostring(code) }, spec.exit_file)
    os.remove(spec.info_file)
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

_G.omp_term_send = function(data)
  return fn.chansend(job, data)
end

-- Every attaching UI lands in Terminal mode, so typed keys reach omp.
api.nvim_create_autocmd("UIEnter", {
  callback = function()
    vim.schedule(function()
      vim.cmd.startinsert()
    end)
  end,
})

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
