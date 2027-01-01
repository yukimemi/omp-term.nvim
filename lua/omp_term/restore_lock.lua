-- Use OS-owned locks so an interrupted restore cannot leave the next editor locked out.
local ffi = require("ffi")
local uv = vim.uv

if vim.fn.has("win32") == 1 then
  ffi.cdef([[
    int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char *, int, uint16_t *, int);
    void * __stdcall CreateFileW(const uint16_t *, unsigned long, unsigned long, void *,
                                 unsigned long, unsigned long, void *);
    unsigned long __stdcall GetLastError(void);
    int __stdcall CloseHandle(void *);
  ]])
  local kernel = ffi.load("kernel32")
  local invalid = ffi.cast("void *", -1)

  return function(path)
    local length = kernel.MultiByteToWideChar(65001, 0, path, -1, nil, 0)
    if length == 0 then
      return nil, "invalid lock path"
    end
    local wide = ffi.new("uint16_t[?]", length)
    if kernel.MultiByteToWideChar(65001, 0, path, -1, wide, length) == 0 then
      return nil, "invalid lock path"
    end
    -- GENERIC_WRITE, no sharing, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL.
    local handle = kernel.CreateFileW(wide, 0x40000000, 0, nil, 4, 0x80, nil)
    if handle == invalid then
      local code = kernel.GetLastError()
      if code == 32 then -- ERROR_SHARING_VIOLATION
        return nil
      end
      return nil, "cannot open lock file (Windows error " .. code .. ")"
    end
    return function()
      kernel.CloseHandle(handle)
    end
  end
end

ffi.cdef("int flock(int fd, int operation);")

return function(path)
  -- Keep the file in place: all contenders must lock the same inode.
  local fd, err = uv.fs_open(path, "a", 384)
  if not fd then
    return nil, err
  end
  if ffi.C.flock(fd, 6) ~= 0 then -- LOCK_EX | LOCK_NB
    local code = ffi.errno()
    uv.fs_close(fd)
    if code == 11 or code == 35 then -- EWOULDBLOCK on Linux or macOS/BSD
      return nil
    end
    return nil, "cannot lock file (errno " .. code .. ")"
  end
  return function()
    uv.fs_close(fd)
  end
end
