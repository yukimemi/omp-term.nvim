local ffi = require("ffi")
local uv = vim.uv
local C = ffi.C

-- Keep the lock file in place: deleting it could let two writers lock different files.
-- The OS releases the lock on close or process exit, even after a forced termination.
-- Return a release function, false if busy, or nil and an error on failure.
if ffi.os == "Windows" then
  ffi.cdef([[
    int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char *, int, wchar_t *, int);
    void * __stdcall CreateFileW(const wchar_t *, unsigned long, unsigned long, void *, unsigned long, unsigned long, void *);
    unsigned long __stdcall GetLastError(void);
    int __stdcall CloseHandle(void *);
  ]])
  local invalid_handle = ffi.cast("void *", -1)
  local last_error = C.GetLastError

  return function(path)
    local size = #path + 1
    local wide = ffi.new("wchar_t[?]", size)
    if C.MultiByteToWideChar(65001, 0, path, -1, wide, size) == 0 then
      return nil, ("cannot convert notes lock path (Windows error %d): %s"):format(last_error(), path)
    end
    -- GENERIC_WRITE, no sharing, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL.
    local handle = C.CreateFileW(wide, 0x40000000, 0, nil, 4, 0x80, nil)
    if handle == invalid_handle then
      local code = last_error()
      if code == 32 then -- ERROR_SHARING_VIOLATION
        return false
      end
      return nil, ("cannot open notes lock (Windows error %d): %s"):format(code, path)
    end
    return function()
      if C.CloseHandle(handle) == 0 then
        return nil, ("CloseHandle failed (Windows error %d)"):format(last_error())
      end
      return true
    end
  end
end

ffi.cdef("int flock(int fd, int operation);")
return function(path)
  local fd, err = uv.fs_open(path, "a", 384)
  if not fd then
    return nil, err
  end
  if C.flock(fd, 6) ~= 0 then -- LOCK_EX | LOCK_NB
    local code = ffi.errno()
    uv.fs_close(fd)
    if -code == uv.errno.EAGAIN then -- EWOULDBLOCK on Linux and macOS
      return false
    end
    return nil, ("flock failed (errno %d): %s"):format(code, path)
  end
  return function()
    return uv.fs_close(fd)
  end
end
