local test = require("mini.test")
local eq = test.expect.equality
local uv = vim.uv
local windows = vim.fn.has("win32") == 1
local host_home = uv.os_uname().sysname == "Darwin"
local enabled = { magi = true }
local root, home, default_home, pending, result, live, client, handles
local custom_url = "http://127.0.0.1:49217"

local function decode(text)
  local ok, value = pcall(vim.json.decode, text)
  return ok and type(value) == "table" and value or nil
end

local function ad_file(pid, base)
  return vim.fs.joinpath(base or root, "web-listeners", tostring(pid) .. ".json")
end

local function write_ad(pid, fields, base)
  local record =
    vim.tbl_extend("force", { pid = pid, version = 1, instance = "8899aabbccddeeff", url = custom_url }, fields or {})
  vim.fn.writefile({ vim.json.encode(record) }, ad_file(pid, base))
  return record
end

local function resolve(scope)
  client.resolve(scope or client.scope(enabled), function(endpoint, err)
    result[#result + 1] = { endpoint = endpoint, err = err }
  end)
end

local function pop(url, payload)
  local request = assert(table.remove(pending, 1), "expected an HTTP request")
  eq(url, request.url)
  eq(payload, request.payload)
  eq(true, request.direct)
  return request.cb
end

local function identity(ad, remote)
  pop(ad.url .. "/api/local-listener")(200, vim.json.encode(remote or { pid = ad.pid, instance = ad.instance }))
end

local function track(handle)
  handles[#handles + 1] = handle
  return handle
end

local function listener(answer)
  local server = track(assert(uv.new_tcp()))
  assert(server:bind("127.0.0.1", 0))
  local requests, connections = {}, 0
  assert(server:listen(
    4,
    vim.schedule_wrap(function(err)
      assert(not err, err)
      local socket = track(assert(uv.new_tcp()))
      assert(server:accept(socket))
      connections = connections + 1
      local connection, buffer = connections, ""
      socket:read_start(vim.schedule_wrap(function(read_err, data)
        assert(not read_err, read_err)
        if not data then
          return
        end
        buffer = buffer .. data
        local header, body = buffer:match("^(.-)\r\n\r\n(.*)$")
        local size = header and (tonumber(header:match("Content%-Length: (%d+)")) or 0)
        if not size or #body < size then
          return
        end
        buffer = body:sub(size + 1)
        local method, path = header:match("^(%u+) (%S+) ")
        requests[#requests + 1] = { method, path, connection, size > 0 and decode(body:sub(1, size)) or nil }
        local status, payload, close, drop = answer(path)
        socket:write(
          ("HTTP/1.1 %d Test\r\nContent-Length: %d\r\n%s\r\n%s"):format(
            status,
            #payload,
            close and "Connection: close\r\n" or "",
            payload
          ),
          function()
            if (close or drop) and not socket:is_closing() then
              socket:close()
            end
          end
        )
      end))
    end)
  ))
  return "http://127.0.0.1:" .. assert(server:getsockname()).port, requests
end

local function rejected(expected)
  local out = assert(result[#result], "expected a resolution result")
  eq(nil, out.endpoint)
  assert(out.err and out.err:find(expected, 1, true), tostring(out.err))
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      root = vim.fn.tempname()
      vim.fn.mkdir(vim.fs.joinpath(root, "web-listeners"), "p")
      home, default_home = root, root
      pending, result, live, handles = {}, {}, {}, {}
      local mock_uv = setmetatable({
        kill = function(pid, signal)
          eq(0, signal)
          assert(pid > 0, "pid 0 is not a listener")
          if pid == uv.os_getpid() then
            return uv.kill(pid, signal)
          elseif live[pid] then
            return 0
          end
          return nil, "no such process", "ESRCH"
        end,
        os_getenv = function(name)
          if name == "MAGI_HOME" then
            return home
          elseif name == "XDG_DATA_HOME" then
            return default_home
          elseif name == "LOCALAPPDATA" then
            error("Windows discovery must not use the LOCALAPPDATA environment variable")
          end
          return uv.os_getenv(name)
        end,
        os_homedir = function()
          return default_home
        end,
      }, { __index = uv })
      local http = {
        decode = decode,
        request = function(url, payload, cb, opts)
          pending[#pending + 1] = { url = url, payload = payload, cb = cb, direct = opts.direct }
        end,
      }
      local env = setmetatable({
        vim = setmetatable({ uv = mock_uv }, { __index = vim }),
        require = function(name)
          if name == "omp_term.http" then
            return http
          elseif name == "omp_term.windows_local_appdata" then
            return function()
              return default_home
            end
          end
          return require(name)
        end,
      }, { __index = _G })
      client = setfenv(assert(loadfile("lua/omp_term/magi_client.lua")), env)()
    end,
    post_case = function()
      for _, handle in ipairs(handles) do
        if not handle:is_closing() then
          handle:close()
        end
      end
      vim.fn.delete(root, "rf")
    end,
  },
})

T["disabled and explicit URLs never read local advertisements"] = function()
  live[1234] = true
  write_ad(1234)
  eq(nil, client.scope({}))

  local bad = client.scope({ magi = true, magi_url = "http://example.com?not-a-base" })
  assert(bad and bad ~= client.scope(enabled))
  resolve(bad)
  eq(0, #pending)
  rejected("Invalid Magi web URL")
  resolve(client.scope({ magi_url = "" }))
  rejected("Invalid Magi web URL")
  eq(0, #pending)

  local explicit = client.scope({ magi_url = " HTTPS://EXAMPLE.COM:443/magi/// " })
  eq(explicit, client.scope({ magi_url = "https://example.com/magi" }))
  resolve(explicit)
  local endpoint = assert(result[#result].endpoint)
  eq("https://example.com/magi", endpoint.url)
  eq(explicit, endpoint.scope)
  eq(0, #pending)
  client.request(endpoint, "/api/talks", nil, function(status)
    eq(200, status)
  end)
  pop("https://example.com/magi/api/talks")(200, "[]")
end

T["uses the platform default and supports native extended Windows paths"] = function()
  home = nil
  local base = host_home and vim.fs.joinpath(root, "Library", "Application Support", "magi")
    or vim.fs.joinpath(root, "magi")
  vim.fn.mkdir(vim.fs.joinpath(base, "web-listeners"), "p")
  local pid = uv.os_getpid()
  local ad = write_ad(pid, nil, base)
  local default = client.scope(enabled)
  resolve()
  identity(ad)
  eq(custom_url, assert(result[1].endpoint).url)

  home = windows and ([=[\\?\]=] .. base:gsub("/", "\\")) or (base .. "/.")
  eq(default, client.scope(enabled))
  resolve()
  identity(ad)
  eq(true, rawequal(result[1].endpoint, result[2].endpoint))
end

T["empty and relative MAGI_HOME use the process cwd"] = function()
  local cwd = assert(uv.cwd())
  home = cwd
  local scope = client.scope(enabled)
  home = ""
  eq(scope, client.scope(enabled))
  home = "."
  eq(scope, client.scope(enabled))
end

T["coalesces in-flight verification but probes again for each resolution"] = function()
  live[1234] = true
  local ad = write_ad(1234)
  resolve()
  resolve()
  eq(1, #pending)
  eq(0, #result)
  identity(ad)
  local endpoint = assert(result[1].endpoint)
  eq(custom_url, endpoint.url)
  eq(true, endpoint.direct)
  eq(true, rawequal(endpoint, result[2].endpoint))

  resolve()
  eq(1, #pending)
  identity(ad)
  eq(true, rawequal(endpoint, result[3].endpoint))
end

for _, peer in ipairs({ "verified", "different", "closing", "dropped" }) do
  T["local send uses only the verified connection: " .. peer] = function()
    local pid = uv.os_getpid()
    local instance = "8899aabbccddeeff"
    local say = "/api/talks/20261220-010203-deadbeef/say"
    local url, requests = listener(function(path)
      if path == "/api/local-listener" then
        return 200,
          vim.json.encode({
            pid = pid,
            instance = peer == "different" and "cafebeefcafebeef" or instance,
          }),
          peer == "closing",
          peer == "dropped"
      end
      return 202, "accepted", true
    end)
    local ad = write_ad(pid, { url = url, instance = instance })
    resolve()
    identity(ad)
    local payload = { text = "Private\nmultiline draft" }
    local out
    client.request(assert(result[1].endpoint), say, payload, function(status, body, not_sent)
      out = { status, body, not_sent }
    end)
    assert(
      vim.wait(2000, function()
        return out ~= nil
      end, 10),
      "send did not complete"
    )
    if peer == "verified" then
      eq({ 202, "accepted", false }, out)
      eq({ { "GET", "/api/local-listener", 1 }, { "POST", say, 1, payload } }, requests)
    else
      eq(nil, out[1])
      if peer == "dropped" then
        -- The old socket may have accepted a write before EOF, but no new
        -- connection may carry the draft, even to the same address and port.
        for _, request in ipairs(requests) do
          eq(1, request[3])
        end
      else
        eq(true, out[3])
        eq({ { "GET", "/api/local-listener", 1 } }, requests)
      end
    end
    eq(0, #pending) -- No curl POST or retry.
  end
end

if windows then
  T["gets the real Windows known folder even with LOCALAPPDATA missing or redirected"] = function()
    local known = require("omp_term.windows_local_appdata")
    local saved = vim.env.LOCALAPPDATA
    local ok, err = pcall(function()
      vim.env.LOCALAPPDATA = nil
      local folder = assert(known())
      vim.env.LOCALAPPDATA = root
      eq(folder, known())
      assert(vim.fs.normalize(folder) ~= vim.fs.normalize(root))
    end)
    vim.env.LOCALAPPDATA = saved
    assert(ok, err)
  end
end

T["accepts numeric IPv6 but rejects malformed records without probing"] = function()
  for pid = 1234, 1253 do
    live[pid] = true
  end
  vim.fn.writefile({ "not JSON at all" }, ad_file(1234))
  write_ad(1235, { version = 2 })
  write_ad(1236, { pid = 1235 })
  write_ad(1237, { instance = "" })
  write_ad(1238, { instance = 7 })
  write_ad(1239, { url = "http://localhost:7878" })
  write_ad(1240, { url = "http://127.0.0.1:70000" })
  write_ad(1241, { url = "http://[1::2::3]:7878" })
  write_ad(1242, { url = "http://127.0.0.1:7878/api" })
  write_ad(1243, { url = "http://127.1:7878" })
  write_ad(1244, { url = "https://127.0.0.1:7878" })
  write_ad(1245, { url = "http://127.0.0.1@127.0.0.2:7878" })
  write_ad(1246, { url = "http://0.0.0.0:7878" })
  write_ad(1247, { url = "http://[::]:7878" })
  write_ad(1248, { url = "http://010.0.0.1:7878" })
  local ad = write_ad(1249, { url = "http://[::1]:40136" })
  write_ad(1251, { instance = "8899aabbccddeef" })
  write_ad(1252, { instance = "8899aabbccddeefg" })
  write_ad(1254) -- Dead PID.
  write_ad(0) -- Never probe process group/self.
  write_ad("01234", { pid = 1234 })
  write_ad("2147483648", { pid = 2147483648 })
  vim.fn.writefile({ vim.json.encode(ad) }, ad_file("1249.json.tmp"))

  resolve()
  eq(1, #pending)
  identity(ad)
  eq(ad.url, assert(result[1].endpoint).url)
end

T["requires matching live identity and rejects redirects"] = function()
  live[1234] = true
  local ad = write_ad(1234)
  local invalid = { "broken", "{}", '{"pid":1234,"instance":"wrong"}', '{"pid":1235,"instance":"8899aabbccddeeff"}' }
  for _, body in ipairs(invalid) do
    resolve()
    pop(ad.url .. "/api/local-listener")(200, body)
    rejected("No verified Magi web listener")
  end
  resolve()
  pop(ad.url .. "/api/local-listener")(302, vim.json.encode({ pid = ad.pid, instance = ad.instance }))
  rejected("No verified Magi web listener")
end

T["does not choose between matching listeners"] = function()
  live[1234], live[1235] = true, true
  local first = write_ad(1234)
  local second = write_ad(1235, { url = "http://127.0.0.1:49218" })
  resolve()
  eq(2, #pending)
  while #pending > 0 do
    local next_ad = pending[1].url == first.url .. "/api/local-listener" and first or second
    identity(next_ad)
  end
  rejected("Multiple Magi web listeners")
end

T["removal, replacement and wrong-home probes cannot publish a stale listener"] = function()
  live[1234] = true
  local ad = write_ad(1234)
  resolve()
  vim.fn.delete(ad_file(1234))
  identity(ad)
  rejected("listener changed")

  write_ad(1234)
  resolve()
  local successor = write_ad(1234, { instance = "0011223344556677" })
  identity(ad)
  rejected("listener changed")
  resolve()
  identity(successor)
  local endpoint = assert(result[#result].endpoint)

  resolve()
  home = vim.fs.joinpath(root, "another-home")
  eq(false, client.current(endpoint))
  identity(successor)
  rejected("listener changed")
  resolve()
  rejected("No verified Magi web listener")
  eq(0, #pending)
end

T["restart and disconnect retire earlier endpoint generations"] = function()
  live[1234] = true
  local ad = write_ad(1234)
  resolve()
  identity(ad)
  local first = assert(result[1].endpoint)
  client.request(first, "/api/talks", nil, function(status, body)
    eq(nil, status)
    eq("connection failed", body)
    eq(true, client.current(first)) -- The current consumer must see its transport error.
  end)
  pop(ad.url .. "/api/talks")(nil, "connection failed")
  resolve()
  identity(ad)
  local recovered = assert(result[2].endpoint)
  eq(false, rawequal(first, recovered))
  eq(false, client.current(first))

  client.request(recovered, "/api/talks", nil, function(status, err)
    eq(nil, status)
    assert(err:find("listener changed", 1, true))
  end)
  local late = pop(ad.url .. "/api/talks")
  local successor = write_ad(1234, { instance = "0011223344556677" })
  resolve()
  identity(successor)
  eq(false, client.current(recovered))
  eq(true, client.current(assert(result[3].endpoint)))
  late(200, "[]")
end

return T
