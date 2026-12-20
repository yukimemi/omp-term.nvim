local ok, ffi = pcall(require, "ffi")
if not ok then
  return function() end
end

ffi.cdef([[
  long __stdcall SHGetKnownFolderPath(const void *folder, unsigned long flags, void *token, uint16_t **path);
  void __stdcall CoTaskMemFree(void *ptr);
  int __stdcall WideCharToMultiByte(unsigned int code_page, unsigned long flags, const uint16_t *wide,
    int chars, char *utf8, int bytes, const char *default_char, int *used_default);
]])

local shell = ffi.load("shell32")
local ole = ffi.load("ole32")
local kernel = ffi.load("kernel32")
-- FOLDERID_LocalAppData, the same known folder used by dirs::data_local_dir().
local folder = ffi.new("struct { uint32_t a; uint16_t b, c; uint8_t d[8]; }[1]", {
  { 0xf1b32785, 0x6fba, 0x4fcf, { 0x9d, 0x55, 0x7b, 0x8e, 0x7f, 0x15, 0x70, 0x91 } },
})

return function()
  local wide = ffi.new("uint16_t *[1]")
  local result
  if shell.SHGetKnownFolderPath(folder, 0, nil, wide) == 0 then
    local bytes = kernel.WideCharToMultiByte(65001, 0, wide[0], -1, nil, 0, nil, nil)
    if bytes > 0 then
      local data = ffi.new("char[?]", bytes)
      if kernel.WideCharToMultiByte(65001, 0, wide[0], -1, data, bytes, nil, nil) == bytes then
        result = ffi.string(data, bytes - 1)
      end
    end
  end
  ole.CoTaskMemFree(wide[0])
  return result
end
