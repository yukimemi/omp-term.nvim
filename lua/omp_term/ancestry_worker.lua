-- Run under nvim -l: Windows process lookups can block the editor for hundreds of milliseconds.
local parents = {}
for _, pid in ipairs(vim.json.decode(io.stdin:read("*a"))) do
  while pid > 0 and parents[tostring(pid)] == nil do
    local ok, proc = pcall(vim.api.nvim_get_proc, pid)
    if not ok or (proc and type(proc.ppid) ~= "number") then
      parents[tostring(pid)] = false
      break
    end
    -- A process that is gone ends the chain; a failed query above leaves it unknown.
    local parent = proc and proc.ppid or 0
    parents[tostring(pid)] = parent
    pid = parent
  end
end
io.stdout:write(vim.json.encode(parents))
