--- Persistent consoles: omp runs in a separate headless Neovim (see hostd.lua) that outlives this editor.
--- The host relays omp's terminal output to the console, so closing the console only detaches it.
local M = {}
local uv = vim.uv

---@class OmpHost
---@field id string
---@field pipe string RPC address of the host Neovim
---@field pid integer
---@field omp_pid integer? child omp process, absent in older host registrations
---@field cwd string
---@field cmd string[]
---@field profile string? absent in older host registrations
---@field terminal_id string?
---@field exit_file string

local function dir()
  return vim.fs.joinpath(vim.fn.stdpath("state"), "omp-term", "hosts")
end

---@param path string
---@return table?
local function read_json(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, text)
  return ok and type(data) == "table" and data or nil
end

---@param info OmpHost
local function forget(info)
  uv.fs_unlink(vim.fs.joinpath(dir(), info.id .. ".json"))
  uv.fs_unlink(info.exit_file)
  if vim.fn.has("win32") == 0 then
    uv.fs_unlink(vim.fs.joinpath(dir(), info.id .. ".sock"))
  end
end

--- Start a host running `cmd` in `cwd` and wait until it is ready.
---@param cmd string[]
---@param cwd string
---@param env table<string, string>? extra environment for omp
---@param terminal_id string? omp breadcrumb identifier (Windows)
---@param size { [1]: integer, [2]: integer } initial terminal width and height
---@return OmpHost? info
---@return string? err
function M.spawn(cmd, cwd, env, terminal_id, size)
  local hosts = dir()
  vim.fn.mkdir(hosts, "p")
  local id = ("%d-%.0f"):format(uv.os_getpid(), uv.hrtime())
  local win = vim.fn.has("win32") == 1
  local pipe
  if win then
    pipe = [[\\.\pipe\omp-term-]] .. id
  else
    pipe = vim.fs.joinpath(hosts, id .. ".sock")
  end
  local info_file = vim.fs.joinpath(hosts, id .. ".json")
  local exit_file = vim.fs.joinpath(hosts, id .. ".exit")
  local spec = { cmd = cmd, cwd = cwd, id = id, pipe = pipe, info_file = info_file, exit_file = exit_file }
  spec.profile = require("omp_term.sessions").launch_profile(cmd, env)
  spec.terminal_id = terminal_id
  spec.width, spec.height = size[1], size[2]
  local hostd = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "hostd.lua")
  local host_env = vim.tbl_extend("force", env or {}, {
    OMP_TERM_HOST = vim.json.encode(spec),
    OMP_TERM_HOSTD = hostd,
    OMP_TERM_NVIM = vim.v.progpath,
    OMP_TERM_PIPE = pipe,
  })
  local argv
  if win then
    -- A hidden console of its own keeps ConPTY working for a Neovim that has no UI and outlives this one.
    argv = {
      vim.fn.exepath("pwsh.exe") ~= "" and "pwsh.exe" or "powershell.exe",
      "-NoProfile",
      "-NonInteractive",
      "-Command",
      [[Start-Process -WindowStyle Hidden -FilePath $env:OMP_TERM_NVIM -ArgumentList @('--headless','-u','NONE','-i','NONE','--listen',$env:OMP_TERM_PIPE,'-c','"lua dofile(vim.env.OMP_TERM_HOSTD)"')]],
    }
  else
    argv = {
      vim.v.progpath,
      "--headless",
      "-u",
      "NONE",
      "-i",
      "NONE",
      "--listen",
      pipe,
      "-c",
      "lua dofile(vim.env.OMP_TERM_HOSTD)",
    }
  end
  local failure
  local started, err = pcall(vim.system, argv, { env = host_env, detach = not win }, function(res)
    if res.code ~= 0 then
      failure = vim.trim(res.stderr or "") ~= "" and vim.trim(res.stderr) or ("exit code " .. res.code)
    end
  end)
  if not started then
    return nil, tostring(err)
  end
  -- Starting a hidden Windows console takes seconds on some machines; say so before the editor blocks.
  vim.api.nvim_echo({ { "omp: starting a persistent session..." } }, false, {})
  vim.cmd("redraw")
  vim.wait(30000, function()
    return failure ~= nil or uv.fs_stat(info_file) ~= nil or uv.fs_stat(exit_file) ~= nil
  end, 25)
  if failure then
    uv.fs_unlink(exit_file)
    return nil, failure
  end
  local info = read_json(info_file)
  if not info then
    uv.fs_unlink(exit_file)
    return nil, "the host did not start omp"
  end
  return info
end

--- RPC channel to a host, or nil when the connection fails.
---@param info OmpHost
---@return integer?
function M.connect(info)
  local ok, ch = pcall(vim.fn.sockconnect, "pipe", info.pipe, { rpc = true })
  if ok and ch > 0 then
    return ch
  end
end

--- Registered hosts; remove leftovers only when the host process is confirmed gone.
---@return OmpHost[]
function M.list()
  local out = {}
  local hosts = dir()
  if not uv.fs_stat(hosts) then
    return out
  end
  for name, kind in vim.fs.dir(hosts) do
    if kind == "file" and name:match("%.json$") then
      local info = read_json(vim.fs.joinpath(hosts, name))
      if info and type(info.pid) == "number" and info.pid > 0 and info.pid % 1 == 0 then
        local _, _, err = uv.kill(info.pid, 0)
        if err == "ESRCH" then
          forget(info)
        else
          out[#out + 1] = info
        end
      end
    end
  end
  table.sort(out, function(a, b)
    return (a.started or 0) < (b.started or 0)
  end)
  return out
end

--- Exit status omp left behind, once the host is gone.
---@param info OmpHost
---@return integer?
function M.take_exit(info)
  local f = io.open(info.exit_file, "rb")
  if not f then
    return nil
  end
  local code = tonumber(f:read("*a"))
  f:close()
  uv.fs_unlink(info.exit_file)
  return code
end

return M
