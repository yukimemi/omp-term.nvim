local M = {}
local http = require("omp_term.http")
local uv = vim.uv
local system = uv.os_uname().sysname
local windows = vim.fn.has("win32") == 1
local separator = windows and "\\" or "/"
local direct = { direct = true }
local unavailable = "No verified Magi web listener in the active MAGI_HOME"
local changed = "Magi web listener changed; reconnect before retrying"
local active

local function child(path, name)
  if windows then
    path = path:gsub("/", "\\")
  end
  return path .. (path:sub(-1) == separator and "" or separator) .. name
end

local function home_scope()
  local home = uv.os_getenv("MAGI_HOME")
  if home == nil then
    local base
    if windows then
      base = require("omp_term.windows_local_appdata")()
    elseif system == "Darwin" then
      base = uv.os_homedir()
      base = base and child(base, "Library/Application Support")
    else
      base = uv.os_getenv("XDG_DATA_HOME")
      if not base or base:sub(1, 1) ~= "/" then
        base = uv.os_homedir()
        base = base and child(base, ".local/share")
      end
    end
    if not base or base == "" then
      return "home:", nil
    end
    home = child(base, "magi")
  end
  if home == "" then
    home = "."
  end
  if windows then
    home = home:gsub("/", "\\")
  end

  -- Resolve existing paths with the OS before removing dot components (they may cross links).
  local real = uv.fs_realpath(home)
  local path = real or home
  if windows then
    path = path:gsub("\\", "/")
    -- libuv can return either spelling; keep the native path for actual I/O.
    path = path:gsub("^//%?/[Uu][Nn][Cc]/", "//"):gsub("^//%?/([A-Za-z]:/)", "%1")
  end
  if path:sub(1, 1) ~= "/" and not (windows and path:match("^%a:/")) then
    if windows and path:match("^%a:") then
      path = vim.fn.fnamemodify(path, ":p")
    else
      path = child(assert(uv.cwd()), path)
    end
  elseif windows and path:match("^/[^/]") then
    local drive = (uv.cwd() or ""):match("^%a:")
    path = drive and (drive .. path) or path
  end
  return "home:" .. vim.fs.normalize(path, { expand_env = false }), real
end

local function port_number(port)
  local n = tonumber(port)
  return n and n >= 1 and n <= 65535 and n or nil
end

local function numeric_ip(ip, family)
  -- Numeric-only lookup validates IPv4/IPv6 without issuing DNS requests.
  local addresses = uv.getaddrinfo(ip, nil, { family = family, numerichost = true, socktype = "stream" })
  return addresses and addresses[1] and addresses[1].addr
end

local function ipv6(ip)
  return ip:find(":", 1, true) and ip:match("^[%x:.]+$") and numeric_ip(ip, "inet6") or nil
end

local function local_url(url)
  if type(url) ~= "string" then
    return nil
  end
  local ip, port = url:match("^http://(%d+%.%d+%.%d+%.%d+):(%d+)$")
  if ip then
    -- Reject alternate IPv4 spellings even when the OS can interpret them.
    port = port_number(port)
    if port and ip ~= "0.0.0.0" and numeric_ip(ip, "inet") == ip then
      return "http://" .. ip .. ":" .. port
    end
    return nil
  end
  ip, port = url:match("^http://%[([^%]]+)%]:(%d+)$")
  if ip then
    port = port_number(port)
    ip = ipv6(ip)
    if ip and ip ~= "::" and port then
      return "http://[" .. ip .. "]:" .. port
    end
  end
end

local function explicit_url(value)
  if type(value) ~= "string" then
    return nil
  end
  local url = vim.trim(value)
  if url:find("[%s%c\\?#]") then
    return nil
  end
  local scheme, authority, path = url:match("^(%a+)://([^/]+)(.*)$")
  scheme = scheme and scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil
  end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^%[([^%]]+)%]:(%d+)$")
    host = host or authority:match("^%[([^%]]+)%]$")
    host = host and ipv6(host)
    host = host and ("[" .. host .. "]")
  else
    host, port = authority:match("^([%w.-]+):(%d+)$")
    host = host or authority:match("^([%w.-]+)$")
    if host then
      local name = host:gsub("%.$", "")
      if name == "" or name:sub(1, 1) == "." or name:find("..", 1, true) then
        return nil
      end
      for label in name:gmatch("[^.]+") do
        if not label:match("^%w") or not label:match("%w$") then
          return nil
        end
      end
      host = host:lower()
    end
  end
  local number = port_number(port)
  if not host or (port and not number) then
    return nil
  end
  if number == (scheme == "http" and 80 or 443) then
    number = nil
  end
  return scheme .. "://" .. host .. (number and (":" .. number) or "") .. path:gsub("/+$", "")
end

--- The configured URL overrides discovery, even when invalid.
function M.scope(config)
  if config.magi_url ~= nil then
    local url = explicit_url(config.magi_url)
    return url and ("url:" .. url) or ("invalid-url:" .. tostring(config.magi_url))
  end
  if config.magi == true then
    local scope = home_scope()
    return scope
  end
end

local function listener_dir(scope)
  local latest, home = home_scope()
  if latest ~= scope or not home then
    return nil
  end
  local dir = child(home, "web-listeners")
  local info = uv.fs_lstat(dir)
  return info and info.type == "directory" and dir or nil
end

local function advertisement(dir, name, pid)
  local path = child(dir, name)
  local info = uv.fs_lstat(path)
  if not info or info.type ~= "file" or info.size > 4096 then
    return nil
  end
  local fd = uv.fs_open(path, "r", 0)
  if not fd then
    return nil
  end
  local text = uv.fs_read(fd, 4097, 0)
  uv.fs_close(fd)
  local ad = text and #text <= 4096 and http.decode(text)
  if
    not ad
    or ad.version ~= 1
    or ad.pid ~= pid
    or type(ad.instance) ~= "string"
    or #ad.instance ~= 16
    or not ad.instance:match("^%x+$")
  then
    return nil
  end
  local url = local_url(ad.url)
  if url and uv.kill(pid, 0) then
    return { pid = pid, instance = ad.instance, url = url }
  end
end

local function scan(scope)
  local ads, count = {}, 0
  local dir = listener_dir(scope)
  local handle = dir and uv.fs_scandir(dir)
  while handle do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "file" or kind == "unknown" or kind == nil then
      local pid = tonumber(name:match("^([1-9]%d*)%.json$"))
      if pid and pid <= 2147483647 then
        local ad = advertisement(dir, name, pid)
        if ad then
          ads[pid] = ad
          count = count + 1
        end
      end
    end
  end
  return ads, count
end

local function same_listener(a, b)
  return a and b and a.pid == b.pid and a.instance == b.instance and a.url == b.url
end

local function publish(state, ad, err)
  local endpoint
  if state ~= active then
    err = changed
  elseif ad then
    endpoint = state.endpoint
    if state.failed or not same_listener(endpoint, ad) then
      endpoint = ad
      endpoint.direct, endpoint.scope = true, state.scope
      state.endpoint, state.failed = endpoint, nil
    end
  else
    state.endpoint, state.failed = nil, nil
  end
  local waiters = state.waiters
  state.waiters = nil
  for _, callback in ipairs(waiters) do
    if endpoint and (active ~= state or state.endpoint ~= endpoint) then
      callback(nil, changed)
    else
      callback(endpoint, err)
    end
  end
end

--- Resolve from a fresh advertisement scan and identity probe; never guess a port.
function M.resolve(scope, cb)
  if not scope then
    active = nil
    return cb(nil, "Magi chats are disabled")
  end
  if not active or active.scope ~= scope then
    active = { scope = scope }
  end
  local state = active
  if state.waiters then
    state.waiters[#state.waiters + 1] = cb
    return
  end
  state.waiters = { cb }
  local url = scope:match("^url:(.+)$")
  if url then
    return publish(state, { url = url })
  elseif scope:sub(1, 5) ~= "home:" then
    return publish(state, nil, "Invalid Magi web URL; configure an HTTP(S) base URL")
  end

  local ads, count = scan(scope)
  if state.endpoint and not same_listener(state.endpoint, ads[state.endpoint.pid]) then
    state.endpoint = nil
  end
  if count == 0 then
    return publish(state, nil, unavailable)
  end
  local remaining, selected, verified = count, nil, 0
  for _, ad in pairs(ads) do
    http.request(ad.url .. "/api/local-listener", nil, function(status, body)
      local identity = status == 200 and http.decode(body)
      if identity and identity.pid == ad.pid and identity.instance == ad.instance then
        selected, verified = ad, verified + 1
      elseif state.endpoint and same_listener(state.endpoint, ad) then
        state.endpoint = nil
      end
      remaining = remaining - 1
      if remaining ~= 0 then
        return
      end
      if state ~= active then
        return publish(state, nil, changed)
      end

      -- The publisher could stop, restart, or be joined by another listener while probing.
      local latest, size = scan(scope)
      if size ~= count then
        return publish(state, nil, changed)
      end
      for pid, original in pairs(ads) do
        if not same_listener(original, latest[pid]) then
          return publish(state, nil, changed)
        end
      end
      if verified > 1 then
        publish(state, nil, "Multiple Magi web listeners match; configure magi_url")
      elseif selected then
        publish(state, selected)
      else
        publish(state, nil, unavailable)
      end
    end, direct)
  end
end

--- False once the endpoint's scope or verified listener generation is no longer current.
function M.current(endpoint)
  if not endpoint or not active or active.endpoint ~= endpoint then
    return false
  end
  if endpoint.pid then
    local dir = listener_dir(endpoint.scope)
    local ad = dir and advertisement(dir, ("%d.json"):format(endpoint.pid), endpoint.pid)
    if not same_listener(endpoint, ad) then
      active.endpoint = nil
      return false
    end
  end
  return true
end

--- Use a freshly resolved endpoint; a transport failure causes the next resolve to create a new generation.
function M.request(endpoint, path, payload, cb)
  local function current()
    return M.current(endpoint) and not active.failed
  end
  if not current() then
    return cb(nil, changed, true)
  end
  local function complete(status, body, not_sent)
    if not M.current(endpoint) then
      return cb(nil, changed, not_sent)
    end
    if not status then
      -- Let this callback report the disconnect before a new resolution replaces its endpoint.
      active.failed = true
    end
    cb(status, body, not_sent)
  end
  if endpoint.pid and payload then
    return require("omp_term.magi_send")(endpoint, path, payload, current, complete)
  end
  http.request(endpoint.url .. path, payload, complete, direct)
end

return M
