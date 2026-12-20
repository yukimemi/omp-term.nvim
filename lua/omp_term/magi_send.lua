local uv = vim.uv
local decode = require("omp_term.http").decode

-- Axum's JSON replies have a Content-Length. Accept only that framing: this
-- connection is private to the two Magi requests, not a general HTTP client.
local function response_header(header)
  local code = tonumber(header:match("^HTTP/1%.1 (%d%d%d) "))
  local length, close
  for name, value in header:gmatch("\r\n([^:\r\n]+):[ \t]*([^\r\n]*)") do
    name, value = name:lower(), vim.trim(value)
    if name == "content-length" then
      if length or not value:match("^%d+$") then
        return
      end
      length = tonumber(value)
    elseif name == "transfer-encoding" then
      return
    elseif name == "connection" then
      close = close or value:lower():find("%f[%w]close%f[^%w]") ~= nil
    end
  end
  if code and length and length < 2 ^ 53 then
    return code, length, close
  end
end

return function(endpoint, path, payload, current, done)
  local authority = endpoint.url:sub(8)
  local ip, port = authority:match("^%[([^%]]+)%]:(%d+)$")
  if not ip then
    ip, port = authority:match("^([^:]+):(%d+)$")
  end
  local socket, err = uv.new_tcp()
  if not socket then
    return done(nil, err, true)
  end
  local finished, posted = false, false
  local timer
  local function finish(code, body)
    if finished then
      return
    end
    finished = true
    if not timer:is_closing() then
      timer:close()
    end
    socket:close()
    done(code, body, not posted)
  end
  timer = vim.defer_fn(function()
    finish(nil, "Magi request timed out")
  end, 5000)

  local function write(data)
    local ok, write_err = socket:write(
      data,
      vim.schedule_wrap(function(error_text)
        if error_text then
          finish(nil, error_text)
        end
      end)
    )
    if not ok then
      finish(nil, write_err)
    end
  end

  local header, code, remaining, closing, chunks = "", nil, nil, nil, {}
  local function receive(read_err, data)
    if finished then
      return
    elseif read_err or not data then
      return finish(nil, read_err or "Magi closed the verified connection")
    end
    if not code then
      header = header .. data
      local first, last = header:find("\r\n\r\n", 1, true)
      if (first or #header) > 16384 then
        return finish(nil, "Magi response headers are too large")
      elseif not first then
        return
      end
      code, remaining, closing = response_header(header:sub(1, first - 1))
      if not code or (not posted and remaining > 4096) then
        return finish(nil, "Invalid Magi response framing")
      end
      data, header = header:sub(last + 1), ""
    end
    if #data > remaining then
      return finish(nil, "Unexpected data in Magi response")
    end
    if data ~= "" then
      chunks[#chunks + 1] = data
    end
    remaining = remaining - #data
    if remaining ~= 0 then
      return
    end
    local body = table.concat(chunks)
    if posted then
      return finish(code, body)
    end

    local identity = code == 200 and decode(body)
    if not identity or identity.pid ~= endpoint.pid or identity.instance ~= endpoint.instance or not current() then
      return finish(nil, "Magi listener identity changed; reconnect before retrying")
    elseif closing then
      return finish(nil, "Magi closed the verified connection")
    end
    code, chunks = nil, {}
    local text = vim.json.encode(payload)
    -- Never reconnect here. Only the socket that supplied this identity may
    -- carry the draft, even if another listener has already rebound its port.
    posted = true
    write(
      ("POST %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"):format(
        path,
        authority,
        #text,
        text
      )
    )
  end

  local connected, connect_err = socket:connect(
    ip,
    tonumber(port),
    vim.schedule_wrap(function(error_text)
      if finished then
        return
      elseif error_text then
        return finish(nil, error_text)
      end
      local reading, read_err = socket:read_start(vim.schedule_wrap(receive))
      if not reading then
        return finish(nil, read_err)
      end
      write("GET /api/local-listener HTTP/1.1\r\nHost: " .. authority .. "\r\n\r\n")
    end)
  )
  if not connected then
    finish(nil, connect_err)
  end
end
