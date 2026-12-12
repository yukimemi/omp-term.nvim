-- Run under nvim -l: Windows process lookups can block the editor for hundreds of milliseconds.
local parents = {}
for _, pid in ipairs(vim.json.decode(io.stdin:read("*a"))) do
  while pid > 0 and parents[tostring(pid)] == nil do
    local ok, proc = pcall(vim.api.nvim_get_proc, pid)
    if not ok or type(proc) ~= "table" or type(proc.ppid) ~= "number" then
      parents[tostring(pid)] = false
      break
    end
    parents[tostring(pid)] = proc.ppid
    pid = proc.ppid
  end
end
io.stdout:write(vim.json.encode(parents))
